defmodule Snodo.OAuth.AuthorizationServer.Store.Memory do
  @moduledoc """
  An in-memory `Snodo.OAuth.AuthorizationServer.Store`, for development,
  tests, and single-node servers that accept losing every registration and
  token on restart.

  Start it under a supervisor with a name, and pass the name as the store's
  argument:

      children = [
        {Snodo.OAuth.AuthorizationServer.Store.Memory, name: MyApp.OAuthStore}
      ]

      store: {Snodo.OAuth.AuthorizationServer.Store.Memory, MyApp.OAuthStore}

  One process serializes every store operation. Every `:sweep_interval`
  milliseconds (default 60,000) it deletes requests, grants, cached
  metadata document clients, and family revocations whose time has passed.
  """

  @behaviour Snodo.OAuth.AuthorizationServer.Store

  use GenServer

  alias Snodo.OAuth.AuthorizationServer.Client
  alias Snodo.OAuth.AuthorizationServer.Grant

  @doc false
  def child_spec(opts) do
    %{id: Keyword.get(opts, :name, __MODULE__), start: {__MODULE__, :start_link, [opts]}}
  end

  @doc """
  Starts the store. Options: `:name`, `:sweep_interval` in milliseconds.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    {name, opts} = Keyword.pop(opts, :name)
    gen_opts = if name, do: [name: name], else: []
    GenServer.start_link(__MODULE__, opts, gen_opts)
  end

  @impl Snodo.OAuth.AuthorizationServer.Store
  def put_client(store, %Client{} = client), do: GenServer.call(store, {:put_client, client})

  @impl Snodo.OAuth.AuthorizationServer.Store
  def register_client(store, %Client{source: :registration} = client, limit),
    do: GenServer.call(store, {:register_client, client, limit})

  @impl Snodo.OAuth.AuthorizationServer.Store
  def get_client(store, client_id), do: GenServer.call(store, {:get_client, client_id})

  @impl Snodo.OAuth.AuthorizationServer.Store
  def put_request(store, key, request), do: GenServer.call(store, {:put_request, key, request})

  @impl Snodo.OAuth.AuthorizationServer.Store
  def get_request(store, key), do: GenServer.call(store, {:get_request, key})

  @impl Snodo.OAuth.AuthorizationServer.Store
  def approve_request(store, key, expected, replacement, now),
    do: GenServer.call(store, {:approve_request, key, expected, replacement, now})

  @impl Snodo.OAuth.AuthorizationServer.Store
  def take_request(store, key), do: GenServer.call(store, {:take_request, key})

  @impl Snodo.OAuth.AuthorizationServer.Store
  def put_grant(store, key, grant), do: GenServer.call(store, {:put_grant, key, grant})

  @impl Snodo.OAuth.AuthorizationServer.Store
  def get_grant(store, key), do: GenServer.call(store, {:get_grant, key})

  @impl Snodo.OAuth.AuthorizationServer.Store
  def exchange_grant(store, key, expected, replacements, now),
    do: GenServer.call(store, {:exchange_grant, key, expected, replacements, now})

  @impl Snodo.OAuth.AuthorizationServer.Store
  def delete_grant(store, key), do: GenServer.call(store, {:delete_grant, key})

  @impl Snodo.OAuth.AuthorizationServer.Store
  def revoke_family(store, family, until),
    do: GenServer.call(store, {:revoke_family, family, until})

  @impl GenServer
  def init(opts) do
    interval = Keyword.get(opts, :sweep_interval, 60_000)

    unless is_integer(interval) and interval > 0,
      do: raise(ArgumentError, ":sweep_interval must be a positive integer")

    schedule(interval)

    {:ok, %{clients: %{}, requests: %{}, grants: %{}, revoked: %{}, sweep_interval: interval}}
  end

  @impl GenServer
  def handle_call({:put_client, client}, _from, state),
    do: {:reply, :ok, put_in(state.clients[client.client_id], client)}

  def handle_call({:register_client, client, limit}, _from, state) do
    count =
      Enum.count_until(
        state.clients,
        fn {_id, stored} -> stored.source == :registration end,
        limit
      )

    cond do
      count == limit ->
        {:reply, {:error, :capacity}, state}

      Map.has_key?(state.clients, client.client_id) ->
        {:reply, {:error, :unavailable}, state}

      true ->
        {:reply, :ok, put_in(state.clients[client.client_id], client)}
    end
  end

  def handle_call({:get_client, client_id}, _from, state),
    do: {:reply, Map.fetch(state.clients, client_id), state}

  def handle_call({:put_request, key, request}, _from, state),
    do: {:reply, :ok, put_in(state.requests[key], request)}

  def handle_call({:get_request, key}, _from, state),
    do: {:reply, Map.fetch(state.requests, key), state}

  def handle_call({:approve_request, key, expected, {code_key, grant}, now}, _from, state) do
    cond do
      not match?(%{^key => ^expected}, state.requests) ->
        {:reply, {:error, :unknown_request}, state}

      expected.expires_at <= now ->
        {:reply, {:error, :expired}, state}

      Map.has_key?(state.grants, code_key) or revoked?(state, grant.family) ->
        {:reply, {:error, :unavailable}, state}

      true ->
        requests = Map.delete(state.requests, key)
        grants = Map.put(state.grants, code_key, {grant, false})
        {:reply, :ok, %{state | requests: requests, grants: grants}}
    end
  end

  def handle_call({:take_request, key}, _from, state) do
    case Map.pop(state.requests, key) do
      {nil, _requests} -> {:reply, :error, state}
      {request, requests} -> {:reply, {:ok, request}, %{state | requests: requests}}
    end
  end

  def handle_call({:put_grant, key, grant}, _from, state) do
    if revoked?(state, grant.family),
      do: {:reply, {:error, :revoked}, state},
      else: {:reply, :ok, put_in(state.grants[key], {grant, false})}
  end

  def handle_call({:get_grant, key}, _from, state) do
    case state.grants do
      %{^key => {grant, _used}} -> {:reply, {:ok, grant}, state}
      _missing -> {:reply, :error, state}
    end
  end

  def handle_call({:exchange_grant, key, expected, replacements, now}, _from, state) do
    case state.grants do
      %{^key => {^expected, true}}
      when expected.expires_at > now and expected.type in [:code, :refresh] ->
        {:reply, :used, state}

      %{^key => {^expected, false}}
      when expected.expires_at > now and expected.type in [:code, :refresh] ->
        exchange(state, key, expected, replacements)

      _missing ->
        {:reply, :error, state}
    end
  end

  def handle_call({:delete_grant, key}, _from, state),
    do: {:reply, :ok, %{state | grants: Map.delete(state.grants, key)}}

  def handle_call({:revoke_family, family, until}, _from, state) do
    grants = Map.reject(state.grants, fn {_key, {grant, _used}} -> grant.family == family end)
    revoked = Map.update(state.revoked, family, until, &max(&1, until))
    {:reply, :ok, %{state | grants: grants, revoked: revoked}}
  end

  @impl GenServer
  def handle_info(:sweep, state) do
    now = now()
    schedule(state.sweep_interval)

    {:noreply,
     %{
       state
       | requests:
           Map.reject(state.requests, fn {_key, request} -> request.expires_at <= now end),
         grants:
           Map.reject(state.grants, fn {_key, {grant, _used}} -> grant.expires_at <= now end),
         revoked: Map.reject(state.revoked, fn {_family, until} -> until <= now end),
         clients: Map.reject(state.clients, fn {_id, client} -> stale?(client, now) end)
     }}
  end

  defp exchange(state, key, grant, replacements) do
    if revoked?(state, grant.family) do
      {:reply, {:error, :revoked}, state}
    else
      grants = Map.put(state.grants, key, {grant, true})

      case insert_replacements(grants, grant.family, replacements) do
        {:ok, grants} -> {:reply, :ok, %{state | grants: grants}}
        {:error, :unavailable} = error -> {:reply, error, state}
      end
    end
  end

  defp insert_replacements(grants, family, [_first | _rest] = replacements) do
    Enum.reduce_while(replacements, {:ok, grants}, fn
      {key, %Grant{family: ^family, type: type} = grant}, {:ok, acc}
      when type in [:access, :refresh] ->
        if Map.has_key?(acc, key),
          do: {:halt, {:error, :unavailable}},
          else: {:cont, {:ok, Map.put(acc, key, {grant, false})}}

      _invalid, _acc ->
        {:halt, {:error, :unavailable}}
    end)
  end

  defp insert_replacements(_grants, _family, []), do: {:error, :unavailable}

  defp revoked?(state, family), do: Map.get(state.revoked, family, 0) > now()

  defp stale?(%Client{expires_at: expires_at}, now) when is_integer(expires_at),
    do: expires_at <= now

  defp stale?(%Client{}, _now), do: false

  defp schedule(interval), do: Process.send_after(self(), :sweep, interval)

  defp now, do: System.os_time(:second)
end
