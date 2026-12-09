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

  One process serializes every call, which makes `use_grant/2` and
  `take_request/2` atomic. Every `:sweep_interval` milliseconds (default
  60,000) it deletes requests, grants, cached metadata document clients, and
  family revocations whose time has passed.
  """

  @behaviour Snodo.OAuth.AuthorizationServer.Store

  use GenServer

  alias Snodo.OAuth.AuthorizationServer.Client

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
  def get_client(store, client_id), do: GenServer.call(store, {:get_client, client_id})

  @impl Snodo.OAuth.AuthorizationServer.Store
  def put_request(store, key, request), do: GenServer.call(store, {:put_request, key, request})

  @impl Snodo.OAuth.AuthorizationServer.Store
  def take_request(store, key), do: GenServer.call(store, {:take_request, key})

  @impl Snodo.OAuth.AuthorizationServer.Store
  def put_grant(store, key, grant), do: GenServer.call(store, {:put_grant, key, grant})

  @impl Snodo.OAuth.AuthorizationServer.Store
  def get_grant(store, key), do: GenServer.call(store, {:get_grant, key})

  @impl Snodo.OAuth.AuthorizationServer.Store
  def use_grant(store, key), do: GenServer.call(store, {:use_grant, key})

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

  def handle_call({:get_client, client_id}, _from, state),
    do: {:reply, Map.fetch(state.clients, client_id), state}

  def handle_call({:put_request, key, request}, _from, state),
    do: {:reply, :ok, put_in(state.requests[key], request)}

  def handle_call({:take_request, key}, _from, state) do
    case Map.pop(state.requests, key) do
      {nil, _requests} -> {:reply, :error, state}
      {request, requests} -> {:reply, {:ok, request}, %{state | requests: requests}}
    end
  end

  def handle_call({:put_grant, key, grant}, _from, state) do
    case Map.fetch(state.revoked, grant.family) do
      {:ok, until} when until > 0 ->
        if until > now(),
          do: {:reply, {:error, :revoked}, state},
          else: store_grant(key, grant, state)

      _no_revocation ->
        store_grant(key, grant, state)
    end
  end

  def handle_call({:get_grant, key}, _from, state) do
    case state.grants do
      %{^key => {grant, _used}} -> {:reply, {:ok, grant}, state}
      _missing -> {:reply, :error, state}
    end
  end

  def handle_call({:use_grant, key}, _from, state) do
    case state.grants do
      %{^key => {grant, true}} ->
        {:reply, {:used, grant}, state}

      %{^key => {grant, false}} ->
        {:reply, {:ok, grant}, put_in(state.grants[key], {grant, true})}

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

  defp store_grant(key, grant, state),
    do: {:reply, :ok, put_in(state.grants[key], {grant, false})}

  defp stale?(%Client{expires_at: expires_at}, now) when is_integer(expires_at),
    do: expires_at <= now

  defp stale?(%Client{}, _now), do: false

  defp schedule(interval), do: Process.send_after(self(), :sweep, interval)

  defp now, do: System.os_time(:second)
end
