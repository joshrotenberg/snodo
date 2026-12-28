defmodule Snodo.Subscription do
  @moduledoc """
  An opened, request-scoped MCP subscription.

  Applications implement `Snodo.Subscription.Source`; this module owns filter
  narrowing, lifecycle safety, bounded pulling, and protocol wire shaping.

  A subscription outlives its request, so it keeps only what it serves. The
  source's `open/3` callback receives the full request context. The context
  stored in the subscription drops request parameters, metadata, client
  capabilities, and transport request details. Negotiated extension settings
  and accepted filter strings are copied out of the request body, so an open
  stream does not keep the body alive.
  """

  alias Snodo.Context
  alias Snodo.Error
  alias Snodo.Extension.Registry, as: ExtensionRegistry
  alias Snodo.JSONValue
  alias Snodo.Server.Executor
  alias Snodo.Subscription.Event
  alias Snodo.Subscription.Filter
  alias Snodo.Subscription.Source
  alias Snodo.Subscription.Source.Config
  alias Snodo.Transport.Context, as: TransportContext

  @subscription_id_key "io.modelcontextprotocol/subscriptionId"

  @type id :: integer() | String.t()
  @type t :: %__MODULE__{
          id: id(),
          protocol: module(),
          context: Context.t(),
          source: Config.t(),
          handle: term(),
          guard: pid(),
          framing: {module(), map()} | nil,
          slot_reservation: {pid(), reference()} | nil,
          accepted_filter: map(),
          extension_registry: ExtensionRegistry.t(),
          extension_filters: %{optional(String.t()) => map()}
        }

  @enforce_keys [
    :id,
    :protocol,
    :context,
    :source,
    :handle,
    :guard,
    :accepted_filter,
    :extension_registry,
    :extension_filters
  ]
  defstruct [
    :id,
    :protocol,
    :context,
    :source,
    :handle,
    :guard,
    :framing,
    :slot_reservation,
    :accepted_filter,
    :extension_registry,
    :extension_filters
  ]

  @doc """
  Opens `source` for the notifications in `requested_filter` that the server
  supports, and returns the opened subscription.

  Serve it with `start_worker/2`. A source guard starts before the opened
  subscription is returned. Transports that supply an owner to `open/5` are
  protected during the handoff; direct callers can hand ownership to the
  worker later.
  """
  @spec open(Config.t(), map(), Context.t()) :: {:ok, t()} | {:error, Error.t()}
  def open(%Config{} = source, requested_filter, %Context{} = context)
      when is_map(requested_filter) do
    open(source, requested_filter, context, ExtensionRegistry.empty(), nil)
  end

  @doc false
  @spec open(Config.t(), map(), Context.t(), ExtensionRegistry.t()) ::
          {:ok, t()} | {:error, Error.t()}
  def open(
        %Config{} = source,
        requested_filter,
        %Context{} = context,
        %ExtensionRegistry{} = extension_registry
      )
      when is_map(requested_filter) do
    open(source, requested_filter, context, extension_registry, nil)
  end

  @doc false
  @spec open(Config.t(), map(), Context.t(), ExtensionRegistry.t(), pid() | nil) ::
          {:ok, t()} | {:error, Error.t()}
  def open(
        %Config{} = source,
        requested_filter,
        %Context{} = context,
        %ExtensionRegistry{} = extension_registry,
        owner
      )
      when is_map(requested_filter) and (is_pid(owner) or is_nil(owner)) do
    core_filter = supported_filter(requested_filter, context.server_capabilities)

    with {:ok, extension_filter, extension_filters} <-
           ExtensionRegistry.subscription_filters(
             extension_registry,
             context.protocol_version,
             requested_filter,
             context
           ),
         {:ok, supported_filter} <- merge_supported_filters(core_filter, extension_filter),
         supported_filter = detach(supported_filter),
         {:ok, accepted_filter, handle} <- source_open(source, supported_filter, context) do
      guard = start_guard(source, handle, owner)

      case validate_accepted_filter(accepted_filter, supported_filter) do
        :ok ->
          accepted_filter = detach(accepted_filter)
          context = retained_context(context)

          {:ok,
           %__MODULE__{
             id: context.request_id,
             protocol: context.protocol,
             context: context,
             source: source,
             handle: handle,
             guard: guard,
             accepted_filter: accepted_filter,
             extension_registry: extension_registry,
             extension_filters: project_extension_filters(accepted_filter, extension_filters)
           }}

        {:error, %Error{} = error} ->
          :ok = close_guard(guard, {:error, error})
          {:error, error}
      end
    else
      {:error, %Error{} = error} -> {:error, error}
    end
  end

  @doc """
  Opens an extension-owned request stream on a stateless protocol.

  Return it from an extension handler with `Snodo.Result.subscription/1`.
  The server transport supplies the stream owner in the request context.
  The source receives an empty core notification filter and the complete
  request context. Its handle is passed to the `Snodo.Subscription.Framing`
  callbacks. An HTTP route that serves a stream selects `stream_mode: :sse`.
  """
  @spec open_request(Source.config(), module(), Context.t()) :: {:ok, t()} | {:error, Error.t()}
  def open_request(
        source,
        framing,
        %Context{request_id: id, transport: %{metadata: %{subscription_owner: owner}}} = context
      )
      when is_pid(owner) and (is_integer(id) or is_binary(id)) do
    with :ok <- request_framing(context.protocol, framing),
         {:ok, subscription} <-
           open(Source.normalize!(source), %{}, context, ExtensionRegistry.empty(), owner) do
      initialize_framing(subscription, framing)
    end
  end

  def open_request(_source, _framing, %Context{}),
    do: {:error, Error.invalid_params("Request streams require a serving transport")}

  defp request_framing(protocol, framing) do
    cond do
      protocol.era() != :stateless ->
        {:error, Error.invalid_params("Request streams require a stateless protocol")}

      is_atom(framing) and Code.ensure_loaded?(framing) and
        function_exported?(framing, :acknowledgement, 2) and
          function_exported?(framing, :notification, 3) ->
        :ok

      true ->
        {:error, Error.internal("Invalid request stream formatter")}
    end
  end

  defp initialize_framing(subscription, formatter) do
    case frame(subscription, formatter, :acknowledgement, []) do
      {:ok, acknowledgement} ->
        {:ok, %{subscription | framing: {formatter, detach(acknowledgement)}}}

      {:error, %Error{} = error} ->
        :ok = close(subscription, {:error, error})
        {:error, error}
    end
  end

  @doc "Returns the first required acknowledgement notification."
  @spec acknowledgement(t()) :: {:ok, map()} | {:error, Error.t()}
  def acknowledgement(%__MODULE__{framing: {_formatter, acknowledgement}}),
    do: {:ok, acknowledgement}

  def acknowledgement(%__MODULE__{} = subscription) do
    shape(subscription, :shape_subscription_ack, [subscription.accepted_filter])
  end

  @doc "Shapes one requested source event or drops an event outside the accepted filter."
  @spec notification(t(), Event.t()) :: {:ok, map()} | :drop | {:error, Error.t()}
  def notification(%__MODULE__{framing: {formatter, _ack}} = subscription, %Event{} = event) do
    with :ok <- event_error(Event.validate(event)) do
      frame(subscription, formatter, :notification, [event])
    end
  end

  def notification(%__MODULE__{} = subscription, %Event{kind: :extension} = event) do
    with :ok <- event_error(Event.validate(event)),
         {:ok, owned_filter} <- Map.fetch(subscription.extension_filters, event.extension_id),
         true <- Filter.subset?(event.selector, owned_filter) do
      ExtensionRegistry.shape_subscription_event(
        subscription.extension_registry,
        event,
        subscription.id,
        subscription.context
      )
    else
      :error -> :drop
      false -> :drop
      {:error, %Error{} = error} -> {:error, error}
    end
  end

  def notification(%__MODULE__{} = subscription, %Event{} = event) do
    with :ok <- event_error(Event.validate(event)),
         true <- requested?(subscription.accepted_filter, event) do
      shape(subscription, :shape_subscription_event, [event])
    else
      false -> :drop
      {:error, %Error{} = error} -> {:error, error}
    end
  end

  def notification(%__MODULE__{}, _invalid) do
    {:error, Error.internal("Subscription source returned an invalid event")}
  end

  @doc "Returns the final successful JSON-RPC response for graceful completion."
  @spec completion(t()) :: {:ok, map()} | {:error, Error.t()}
  def completion(%__MODULE__{framing: framing, id: id}) when not is_nil(framing) do
    {:ok,
     %{
       "jsonrpc" => "2.0",
       "id" => id,
       "result" => %{"resultType" => "complete", "_meta" => %{@subscription_id_key => id}}
     }}
  end

  def completion(%__MODULE__{} = subscription) do
    shape(subscription, :shape_subscription_result, [])
  end

  @doc "Returns a terminal JSON-RPC error response for a failed open stream."
  @spec failure(t(), term()) :: map()
  def failure(%__MODULE__{id: id}, reason) do
    %{
      "jsonrpc" => "2.0",
      "id" => id,
      "error" => Error.to_json_rpc(Error.internal("Subscription source failed", reason))
    }
  end

  @doc """
  Starts a monitored, demand-driven source worker owned by `owner`.

  After each `continue/1`, the owner receives
  `{:mcp_subscription, worker, outcome}` where the outcome is `{:ok, event}`,
  `:closed`, or `{:error, reason}`.

  When `open/5` received an owner, the guard watches it during the handoff.
  This call hands the guard to `owner` before starting the pull worker. If the
  owner exits, the guard closes the source and the worker stops its puller.
  """
  @spec start_worker(t(), pid()) :: {pid(), reference()}
  def start_worker(%__MODULE__{} = subscription, owner) when is_pid(owner) do
    transfer_guard(subscription.guard, owner)
    spawn_monitor(fn -> run_worker(subscription, owner, &source_next/1) end)
  end

  @doc false
  @spec start_notification_worker(t(), pid()) :: {pid(), reference()}
  def start_notification_worker(%__MODULE__{} = subscription, owner) when is_pid(owner) do
    transfer_guard(subscription.guard, owner)
    spawn_monitor(fn -> run_worker(subscription, owner, &next_notification/1) end)
  end

  @doc false
  @spec start_notification_worker(t(), pid(), (map() -> term())) :: {pid(), reference()}
  def start_notification_worker(%__MODULE__{} = subscription, owner, map_notification)
      when is_pid(owner) and is_function(map_notification, 1) do
    transfer_guard(subscription.guard, owner)

    next = fn subscription ->
      with {:ok, notification} <- next_notification(subscription),
           do: {:ok, map_notification.(notification)}
    end

    spawn_monitor(fn -> run_worker(subscription, owner, next, true) end)
  end

  @doc false
  @spec continue(pid()) :: :ok
  def continue(worker) when is_pid(worker) do
    send(worker, :mcp_subscription_continue)
    :ok
  end

  @doc """
  Stops a worker and removes its process monitor.

  The worker exits without closing the source handle; the subscription guard
  handles `close/2` and owner exit.
  """
  @spec stop_worker(pid(), reference()) :: :ok
  def stop_worker(worker, monitor) when is_pid(worker) and is_reference(monitor) do
    Process.demonitor(monitor, [:flush])
    if Process.alive?(worker), do: Process.exit(worker, :shutdown)
    :ok
  end

  @doc "Closes the application-owned source handle once with an explicit reason."
  @spec close(t(), Source.close_reason()) :: :ok
  def close(%__MODULE__{guard: guard, slot_reservation: reservation}, reason) do
    :ok = close_guard(guard, reason)
    Executor.release_reservation(reservation)
  end

  defp close_guard(guard, reason) do
    monitor = Process.monitor(guard)
    send(guard, {:subscription_guard_close, reason})

    receive do
      {:DOWN, ^monitor, :process, ^guard, _reason} -> :ok
    end
  end

  # A source's `next/2` may block until an event arrives, so a linked puller
  # calls it while the worker watches the owner. The guard alone closes the
  # source, so an owner exit between close/2 and stop_worker/2 cannot close it
  # a second time.
  defp run_worker(subscription, owner, next, stop_unconditionally \\ false) do
    _previous = if stop_unconditionally, do: Process.flag(:trap_exit, true)
    owner_monitor = Process.monitor(owner)
    worker = self()
    puller = spawn_link(fn -> pull_loop(subscription, owner, worker, next) end)
    watch_owner(owner_monitor, puller, stop_unconditionally)
  end

  defp watch_owner(owner_monitor, puller, stop_unconditionally) do
    receive do
      :mcp_subscription_continue ->
        send(puller, :mcp_subscription_continue)
        watch_owner(owner_monitor, puller, stop_unconditionally)

      {:DOWN, ^owner_monitor, :process, _owner, _reason} ->
        :ok = stop_puller(puller, stop_unconditionally)
        exit(:shutdown)

      {:EXIT, ^puller, reason} ->
        exit(reason)

      {:EXIT, _caller, :shutdown} ->
        :ok = stop_puller(puller, stop_unconditionally)
        exit(:shutdown)
    end
  end

  # A caller-supplied notification decoder can trap exits in the puller.
  defp stop_puller(puller, true) do
    Process.unlink(puller)
    Process.exit(puller, :kill)
    :ok
  end

  defp stop_puller(_puller, false), do: :ok

  defp start_guard(source, handle, owner) do
    opener = self()
    ready = make_ref()

    guard =
      spawn(fn ->
        owner_monitor = if is_pid(owner), do: Process.monitor(owner), else: nil
        send(opener, {:subscription_guard_ready, ready})
        watch_guard(source, handle, owner_monitor)
      end)

    receive do
      {:subscription_guard_ready, ^ready} -> guard
    end
  end

  defp watch_guard(source, handle, owner_monitor) do
    receive do
      {:subscription_guard, from, reference, {:transfer, owner}} ->
        new_monitor = Process.monitor(owner)
        if owner_monitor, do: Process.demonitor(owner_monitor, [:flush])
        send(from, {:subscription_guard, reference})
        watch_guard(source, handle, new_monitor)

      {:subscription_guard_close, reason} ->
        :ok = safe_close(source, handle, reason)

      {:DOWN, ^owner_monitor, :process, _owner, {:cancelled, _} = reason} ->
        :ok = safe_close(source, handle, reason)

      {:DOWN, ^owner_monitor, :process, _owner, reason} ->
        :ok = safe_close(source, handle, {:disconnected, {:owner_down, reason}})
    end
  end

  defp transfer_guard(guard, owner), do: call_guard(guard, {:transfer, owner})

  defp call_guard(guard, request) do
    reference = make_ref()
    monitor = Process.monitor(guard)
    send(guard, {:subscription_guard, self(), reference, request})

    receive do
      {:subscription_guard, ^reference} ->
        Process.demonitor(monitor, [:flush])
        :ok

      {:DOWN, ^monitor, :process, ^guard, _reason} ->
        :ok
    end
  end

  defp pull_loop(subscription, owner, worker, next) do
    receive do
      :mcp_subscription_continue ->
        send(owner, {:mcp_subscription, worker, next.(subscription)})
        pull_loop(subscription, owner, worker, next)
    end
  end

  defp next_notification(subscription) do
    with {:ok, event} <- source_next(subscription), do: notification(subscription, event)
  end

  defp source_open(%Config{module: module, options: options}, filter, context) do
    case module.open(filter, context, options) do
      {:ok, accepted, handle} when is_map(accepted) ->
        {:ok, accepted, handle}

      {:error, %Error{} = error} ->
        {:error, error}

      {:error, reason} ->
        {:error, Error.internal("Subscription source failed to open", reason)}

      invalid ->
        {:error, Error.internal("Subscription source returned an invalid open result", invalid)}
    end
  rescue
    exception -> {:error, Error.internal("Subscription source failed to open", exception)}
  catch
    kind, reason -> {:error, Error.internal("Subscription source failed to open", {kind, reason})}
  end

  defp source_next(%__MODULE__{
         source: %Config{module: module, options: options},
         handle: handle
       }) do
    case module.next(handle, options) do
      {:ok, %Event{} = event} -> {:ok, event}
      :closed -> :closed
      {:error, reason} -> {:error, reason}
      invalid -> {:error, {:invalid_next_result, invalid}}
    end
  rescue
    exception -> {:error, exception}
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  defp safe_close(%Config{module: module, options: options}, handle, reason) do
    _ignored = module.close(handle, reason, options)
    :ok
  rescue
    _exception -> :ok
  catch
    _kind, _reason -> :ok
  end

  defp supported_filter(requested, capabilities) do
    %{}
    |> maybe_accept_boolean(
      requested,
      "toolsListChanged",
      get_in(capabilities, ["tools", "listChanged"]) == true
    )
    |> maybe_accept_boolean(
      requested,
      "promptsListChanged",
      get_in(capabilities, ["prompts", "listChanged"]) == true
    )
    |> maybe_accept_boolean(
      requested,
      "resourcesListChanged",
      get_in(capabilities, ["resources", "listChanged"]) == true
    )
    |> maybe_accept_resources(requested, capabilities)
  end

  defp maybe_accept_boolean(filter, requested, key, true) do
    if Map.get(requested, key) == true, do: Map.put(filter, key, true), else: filter
  end

  defp maybe_accept_boolean(filter, _requested, _key, false), do: filter

  defp maybe_accept_resources(filter, requested, capabilities) do
    if get_in(capabilities, ["resources", "subscribe"]) == true do
      case Map.get(requested, "resourceSubscriptions") do
        resources when is_list(resources) -> Map.put(filter, "resourceSubscriptions", resources)
        _missing -> filter
      end
    else
      filter
    end
  end

  # The worker and transport hold this context for the stream's lifetime.
  # Source.open/3 sees the full request first. Later shaping keeps server and
  # negotiated state without the request's raw metadata or transport details.
  defp retained_context(context) do
    %{
      context
      | request_id: detach(context.request_id),
        request_method: detach(context.request_method),
        client_info: nil,
        client_capabilities: %{},
        transport: %TransportContext{transport: context.transport.transport},
        request_params: %{},
        input_responses: %{},
        request_state: nil,
        cancellation: nil,
        progress: nil,
        dispatch_check: nil,
        metadata: %{},
        auth: detach(context.auth),
        extensions: detach(context.extensions)
    }
  end

  # A string decoded from a request body can be a sub-binary that keeps the
  # whole body alive. Copy those so an open subscription retains only its own
  # values.
  defp detach(value) when is_binary(value) do
    if :binary.referenced_byte_size(value) > byte_size(value),
      do: :binary.copy(value),
      else: value
  end

  defp detach(value) when is_list(value), do: Enum.map(value, &detach/1)

  defp detach(%{__struct__: module} = value) when is_atom(module) do
    fields = value |> Map.from_struct() |> Map.new(fn {key, item} -> {key, detach(item)} end)
    struct(module, fields)
  end

  defp detach(value) when is_map(value) do
    value |> Map.to_list() |> Map.new(fn {key, item} -> {detach(key), detach(item)} end)
  end

  defp detach(value) when is_tuple(value) do
    value |> Tuple.to_list() |> Enum.map(&detach/1) |> List.to_tuple()
  end

  defp detach(value), do: value

  defp validate_accepted_filter(accepted, supported) do
    if Filter.subset?(accepted, supported),
      do: :ok,
      else: {:error, Error.internal("Subscription source accepted notifications not requested")}
  end

  defp requested?(filter, %Event{kind: :tools_list_changed}),
    do: Map.get(filter, "toolsListChanged") == true

  defp requested?(filter, %Event{kind: :prompts_list_changed}),
    do: Map.get(filter, "promptsListChanged") == true

  defp requested?(filter, %Event{kind: :resources_list_changed}),
    do: Map.get(filter, "resourcesListChanged") == true

  defp requested?(filter, %Event{kind: :resource_updated, uri: uri}) do
    uri in Map.get(filter, "resourceSubscriptions", [])
  end

  defp requested?(_filter, %Event{}), do: false

  defp merge_supported_filters(core_filter, extension_filter) do
    case Filter.merge(core_filter, extension_filter) do
      {:ok, merged} ->
        {:ok, merged}

      {:error, collisions} ->
        {:error,
         Error.internal("Extension subscription filters collide with core", %{keys: collisions})}
    end
  end

  defp project_extension_filters(accepted_filter, extension_filters) do
    extension_filters
    |> Enum.map(fn {id, contribution} ->
      {id, Filter.project(accepted_filter, contribution)}
    end)
    |> Enum.reject(fn {_id, contribution} -> map_size(contribution) == 0 end)
    |> Map.new()
  end

  defp shape(%__MODULE__{protocol: protocol, context: context} = subscription, callback, args) do
    # function_exported?/3 is false for a module not yet loaded.
    if Code.ensure_loaded?(protocol) and function_exported?(protocol, callback, length(args) + 2) do
      value = apply(protocol, callback, args ++ [subscription.id, context])

      if is_map(value) and JSONValue.valid?(value),
        do: {:ok, value},
        else: {:error, Error.internal("Protocol produced an invalid subscription message")}
    else
      {:error, Error.internal("Protocol does not implement subscription wire shaping")}
    end
  rescue
    exception ->
      {:error, Error.internal("Protocol failed to shape a subscription message", exception)}
  end

  defp frame(subscription, formatter, callback, args) do
    result =
      apply(formatter, callback, args ++ [subscription.handle, subscription.context])

    case result do
      {method, params} when is_binary(method) and method != "" and is_map(params) ->
        request_notification(subscription.id, method, params)

      :drop when callback == :notification ->
        :drop

      {:error, %Error{} = error} ->
        {:error, error}

      _invalid ->
        {:error, Error.internal("Invalid request stream notification")}
    end
  catch
    kind, reason -> {:error, Error.internal("Request stream formatter failed", {kind, reason})}
  end

  defp request_notification(id, method, params) do
    with metadata when is_map(metadata) <- Map.get(params, "_meta", %{}),
         params = Map.put(params, "_meta", Map.put(metadata, @subscription_id_key, id)),
         frame = %{"jsonrpc" => "2.0", "method" => method, "params" => params},
         true <- JSONValue.valid_utf8?(frame) do
      {:ok, frame}
    else
      _invalid -> {:error, Error.internal("Invalid request stream notification")}
    end
  end

  defp event_error(:ok), do: :ok
  defp event_error({:error, message}), do: {:error, Error.internal(message)}
end
