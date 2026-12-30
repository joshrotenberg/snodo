defmodule Snodo.Extensions.Events.Client do
  @moduledoc """
  Opens MCP Events push streams and manages webhook subscription requests.
  """

  alias Snodo.Client
  alias Snodo.Client.Response
  alias Snodo.Client.Subscription
  alias Snodo.Client.Transport
  alias Snodo.Error
  alias Snodo.Extensions.Events
  alias Snodo.Extensions.Events.Push
  alias Snodo.Extensions.Events.Request
  alias Snodo.Extensions.Events.Webhook.Routes

  @version "2026-07-28"
  @stream "events/stream"
  @subscribe "events/subscribe"
  @unsubscribe "events/unsubscribe"
  @subscription_id "io.modelcontextprotocol/subscriptionId"
  @active "notifications/events/active"
  @terminated "notifications/events/terminated"
  @updates ~w(notifications/events/event notifications/events/heartbeat notifications/events/error)

  @doc """
  Opens a push stream for a descriptor returned by `events/list` and the
  supplied string-keyed arguments. The client checks `server/discover` for
  Events support on the selected protocol version before it sends
  `events/stream`. The descriptor must offer `"push"`. Its `inputSchema`
  supplies the argument mirrors when using HTTP.

  Returns `{:ok, subscription}` with the initial
  `notifications/events/active` params in `subscription.accepted`. Later
  active updates, events, heartbeats, recoverable errors and the terminal
  notification reach the owner through the same demand-based handle. A
  terminal notification is followed by `{:closed, {:error, error}}`.
  Opening failures return `{:error, %Snodo.Error{}}`.

  Options:

    * `:cursor` - the last processed cursor to replay from. Defaults to
      `nil`, which starts at the current position.
    * `:max_age_ms` - optional replay age limit in milliseconds.
    * `:heartbeat_ms` - optional requested heartbeat interval in
      milliseconds. The server's granted `"heartbeatMs"` is authoritative.
    * `:timeout` - limits discovery and the wait for the initial grant,
      separately. Defaults to the client's request timeout. A direct client
      dispatches in-process and does not apply a request timeout. On owner
      exit, a blocked direct dispatch stops after one second. The Events
      relay can wait up to 30 seconds to clean up a late source handle.
    * `:max_buffer`, `:overflow`, `:meta`, `:trace_context` - as in
      `Snodo.Client.listen/3`.

  The caller owns the subscription, saves its cursor, and decides when to
  reconnect. Call `Snodo.Client.Subscription.close/1` to cancel.
  """
  @spec open_push(Client.t(), map(), map(), keyword()) ::
          {:ok, Subscription.t()} | {:error, Error.t()}
  def open_push(%Client{} = client, descriptor, arguments, opts \\ []) when is_list(opts) do
    with {:ok, params, schema} <- push_params(descriptor, arguments, opts),
         :ok <- advertised(client, @stream, Keyword.take(opts, [:timeout])) do
      stream_opts =
        opts
        |> Keyword.take([:timeout, :max_buffer, :overflow, :meta, :trace_context])
        |> Keyword.merge(
          extension: Events,
          argument_schema: schema,
          decode: &decode/3,
          abortable_open: true
        )

      Client.open_stream(client, @stream, params, stream_opts)
    end
  end

  @doc """
  Subscribes or refreshes an Events webhook on a server that advertises Events.

  Pass protocol-native string keys in `params`, including the event `"name"`,
  `"arguments"`, and webhook `"delivery"` object. Options are as in
  `Snodo.Client.request/4`. Over HTTP, supply the event's `"inputSchema"` as
  `:argument_schema` to mirror annotated arguments into routing headers.

  The caller keeps the subscription key and schedules refreshes before
  `"refreshBefore"`. Grant and payload cursors track the server's delivery
  watermark, which can advance past abandoned deliveries. To recover
  unprocessed events when recreating a lease, use a source position through
  which processing is known to be durable.
  """
  @spec subscribe_webhook(Client.t(), map(), keyword()) :: Client.response()
  def subscribe_webhook(%Client{} = client, params, opts \\ [])
      when is_map(params) and is_list(opts) do
    request_webhook(client, @subscribe, params, opts)
  end

  @doc """
  Removes an Events webhook on a server that advertises Events.

  Pass the subscription's event `"name"`, `"arguments"`, and a `"delivery"`
  object containing the original callback `"url"`. Options are as in
  `subscribe_webhook/3`.
  """
  @spec unsubscribe_webhook(Client.t(), map(), keyword()) :: Client.response()
  def unsubscribe_webhook(%Client{} = client, params, opts \\ [])
      when is_map(params) and is_list(opts) do
    request_webhook(client, @unsubscribe, params, opts)
  end

  defp request_webhook(client, method, params, opts) do
    with :ok <- advertised(client, method, Keyword.take(opts, [:timeout, :bypass_cache])) do
      Client.request(client, method, params, Keyword.put(opts, :extension, Routes))
    end
  end

  defp push_params(
         %{"name" => name, "delivery" => delivery, "inputSchema" => schema},
         arguments,
         opts
       )
       when is_list(delivery) and is_map(schema) do
    params =
      %{"name" => name, "arguments" => arguments}
      |> put_option(opts, :cursor, "cursor")
      |> put_option(opts, :max_age_ms, "maxAgeMs")
      |> put_option(opts, :heartbeat_ms, "heartbeatMs")

    if "push" in delivery do
      with :ok <- Push.validate_request(params), do: {:ok, params, schema}
    else
      {:error, Error.invalid_params("The Events descriptor does not offer push delivery")}
    end
  end

  defp push_params(_descriptor, _arguments, _opts),
    do:
      {:error,
       Error.invalid_params("Expected an Events descriptor with delivery and inputSchema")}

  defp put_option(params, opts, option, key) do
    case Keyword.fetch(opts, option) do
      {:ok, value} -> Map.put(params, key, value)
      :error -> params
    end
  end

  defp advertised(%Client{protocol: @version} = client, method, opts) do
    with {:ok, discovery} <- Client.discover(client, opts),
         %{"supportedVersions" => versions, "capabilities" => %{"extensions" => extensions}}
         when is_list(versions) and is_map(extensions) <- discovery,
         true <- @version in versions and is_map(Map.get(extensions, Events.id())) do
      :ok
    else
      {:error, %Error{}} = error -> error
      _undiscovered -> unavailable(client.protocol, method, "The server did not advertise Events")
    end
  end

  defp advertised(client, @stream, _opts),
    do: unavailable(client.protocol, @stream, "Events push requires protocol #{@version}")

  defp advertised(client, method, _opts),
    do: unavailable(client.protocol, method, "Events webhooks require protocol #{@version}")

  defp unavailable(version, method, message) do
    {:error,
     %Error{
       code: -32_601,
       kind: :protocol,
       message: message,
       data: %{"method" => method, "protocolVersion" => version}
     }}
  end

  defp decode(
         phase,
         id,
         %{"method" => method, "params" => %{"_meta" => %{@subscription_id => id}} = params} =
           notification
       )
       when not is_map_key(notification, "id"),
       do: decode_frame(phase, method, params)

  defp decode(_phase, _id, _message), do: :ignore

  defp decode_frame(phase, @active, %{"heartbeatMs" => heartbeat} = params) do
    cursor = Map.get(params, "cursor")

    if Request.whole_number?(heartbeat, 1) and (is_nil(cursor) or is_binary(cursor)) and
         is_boolean(Map.get(params, "truncated", false)) do
      active_frame(phase, params)
    else
      malformed("active", params)
    end
  end

  defp decode_frame(_phase, @active, params), do: malformed("active", params)

  defp decode_frame(
         _phase,
         @terminated,
         %{"error" => %{"code" => code, "message" => message} = error} = params
       )
       when is_integer(code) and is_binary(message) do
    {:error, error} = Response.decode(%{"error" => error})
    {:terminate, @terminated, params, error}
  end

  defp decode_frame(_phase, @terminated, params), do: malformed("terminated", params)

  defp decode_frame(:open, method, params) when method in @updates,
    do: {:notification, method, params}

  defp decode_frame(_phase, _method, _params), do: :ignore

  defp active_frame(:opening, params), do: {:acknowledge, params}
  defp active_frame(:open, params), do: {:notification, @active, params}

  defp malformed(name, params),
    do:
      {:error,
       Transport.connection_error("The server sent invalid Events #{name} params", params)}
end
