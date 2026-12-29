defmodule Snodo.Extensions.Events.Push.Relay do
  @moduledoc false

  use GenServer

  alias Snodo.Error
  alias Snodo.Extensions.Events.Occurrence
  alias Snodo.JSONValue
  alias Snodo.Server.Executor
  alias Snodo.Subscription.Event

  @extension_id "io.modelcontextprotocol/events"
  @abandoned_open_timeout 30_000

  def open(config, request, context) do
    case GenServer.start(__MODULE__, {config, request, context, self()}) do
      {:ok, relay} ->
        with {:ok, acknowledgement, slot_reservation} <-
               GenServer.call(relay, :await_open, :infinity) do
          {:ok, relay, acknowledgement, slot_reservation}
        end

      {:error, {:shutdown, %Error{} = error}} ->
        {:error, error}

      {:error, reason} ->
        {:error, Error.internal("Could not start Events push source", reason)}
    end
  catch
    :exit, reason -> {:error, Error.internal("Events push source stopped while opening", reason)}
  end

  def next(relay), do: GenServer.call(relay, :next, :infinity)

  def adopt(relay) do
    GenServer.call(relay, :adopt)
  catch
    :exit, reason -> {:error, Error.internal("Events push source stopped during handoff", reason)}
  end

  def stop(relay, reason) do
    GenServer.stop(relay, {:shutdown, {:source_close, reason}}, :infinity)
  catch
    :exit, _reason -> :ok
  end

  @impl true
  def init({config, request, context, opener}) do
    Process.flag(:trap_exit, true)

    case reserve_slot(context.transport.metadata[:subscription_slot]) do
      {:ok, slot_reservation, open_reservation} ->
        state = %{
          source: config.source,
          handle: :unopened,
          descriptor: config.descriptor,
          validator: config.validator,
          cursor: nil,
          heartbeat_ms: request["heartbeatMs"],
          waiting: nil,
          puller: nil,
          pending: :none,
          done?: false,
          opener_monitor: Process.monitor(opener),
          slot_reservation: slot_reservation,
          open_reservation: open_reservation,
          admission: :pending,
          opening: nil,
          source_owner: nil,
          awaiting_open: nil,
          abandoned: nil
        }

        {:ok, state, {:continue, {:open, request, context, opener}}}

      {:error, %Error{} = error} ->
        {:stop, {:shutdown, error}}
    end
  end

  @impl true
  def handle_continue({:open, request, context, opener}, state) do
    if Process.alive?(opener) do
      {:noreply, %{state | opening: start_open(state.source, request, context)}}
    else
      {:stop, :normal, state}
    end
  end

  defp start_open(source, request, context) do
    relay = self()

    spawn_link(fn ->
      result = open_source(source, request, context)
      send(relay, {:opened, self(), result})
      if match?({:ok, _, _}, result), do: keep_source_owner_alive(relay)
    end)
  end

  # A successful handle can own resources tied to the opening process.
  defp keep_source_owner_alive(relay) do
    monitor = Process.monitor(relay)

    receive do
      {:DOWN, ^monitor, :process, ^relay, _reason} -> :ok
    end
  end

  defp open_source({module, options}, request, context) do
    case module.open(request, context, options) do
      {:ok, _position, _handle} = result -> result
      {:error, %Error{}} = result -> result
      _invalid -> {:error, Error.internal("Invalid Events push source open result")}
    end
  rescue
    exception -> {:error, Error.internal("Events push source failed to open", exception)}
  catch
    kind, reason -> {:error, Error.internal("Events push source failed to open", {kind, reason})}
  end

  @impl true
  def handle_call(:await_open, from, %{admission: :pending} = state),
    do: {:noreply, %{state | awaiting_open: from}}

  def handle_call(:await_open, _from, %{admission: {:ok, acknowledgement}} = state),
    do: {:reply, {:ok, acknowledgement, state.slot_reservation}, state}

  def handle_call(:await_open, from, %{admission: {:error, error}} = state),
    do: reject_open(state, error, from)

  def handle_call(:adopt, _from, state) do
    Process.demonitor(state.opener_monitor, [:flush])
    :ok = Executor.release_reservation(state.open_reservation)
    {:reply, :ok, %{state | opener_monitor: nil, admission: :accepted, open_reservation: nil}}
  end

  def handle_call(:next, _from, %{done?: true} = state), do: {:reply, :closed, state}

  def handle_call(:next, _from, %{pending: {:item, item}} = state) do
    {outcome, state} = frame(item, %{state | pending: :none})
    {:reply, outcome, state}
  end

  def handle_call(:next, from, state) do
    reference = make_ref()
    timer = Process.send_after(self(), {:heartbeat, reference}, state.heartbeat_ms)
    puller = state.puller || start_pull(state)
    {:noreply, %{state | waiting: {from, timer, reference}, puller: puller}}
  end

  @impl true
  def handle_info({:opened, opening, result}, %{opening: opening} = state) do
    state = %{state | opening: nil}
    state = if match?({:ok, _, _}, result), do: %{state | source_owner: opening}, else: state
    finish_open(apply_open_result(result, state))
  end

  def handle_info({:push_item, puller, item}, %{puller: puller, waiting: nil} = state),
    do: {:noreply, %{state | puller: nil, pending: {:item, item}}}

  def handle_info(
        {:push_item, puller, item},
        %{puller: puller, waiting: {from, timer, _}} = state
      ) do
    Process.cancel_timer(timer)
    {outcome, state} = frame(item, %{state | waiting: nil, puller: nil})
    GenServer.reply(from, outcome)
    {:noreply, state}
  end

  def handle_info({:heartbeat, reference}, %{waiting: {from, _timer, reference}} = state) do
    GenServer.reply(from, notification(state, "heartbeat", %{"cursor" => state.cursor}))
    {:noreply, %{state | waiting: nil}}
  end

  def handle_info({:heartbeat, _old_reference}, state), do: {:noreply, state}

  def handle_info({:EXIT, opening, reason}, %{opening: opening} = state) do
    handle_info(
      {:opened, opening, {:error, Error.internal("Events push source failed to open", reason)}},
      state
    )
  end

  def handle_info({:EXIT, puller, reason}, %{puller: puller} = state) do
    handle_info({:push_item, puller, {:source_failed, reason}}, state)
  end

  def handle_info({:EXIT, owner, reason}, %{source_owner: owner} = state) do
    {:stop, {:shutdown, {:source_close, {:error, reason}}}, state}
  end

  def handle_info({:EXIT, _finished_worker, _reason}, state), do: {:noreply, state}

  def handle_info(:abandoned_open_timeout, state) do
    {:stop, {:shutdown, {:source_close, state.abandoned}}, state}
  end

  def handle_info({:DOWN, monitor, :process, _opener, reason}, %{opener_monitor: monitor} = state) do
    reason = {:disconnected, {:opener_down, reason}}

    if state.opening do
      :ok = Executor.release_reservation(state.slot_reservation)
      Process.send_after(self(), :abandoned_open_timeout, @abandoned_open_timeout)
      {:noreply, %{state | abandoned: reason, slot_reservation: nil, awaiting_open: nil}}
    else
      {:stop, {:shutdown, {:source_close, reason}}, state}
    end
  end

  defp apply_open_result({:ok, position, handle}, state) do
    {cursor, admission} = initial_position(position, state.heartbeat_ms)
    %{state | handle: {:opened, handle}, cursor: cursor, admission: admission}
  end

  defp apply_open_result({:error, error}, state), do: %{state | admission: {:error, error}}

  defp finish_open(%{abandoned: reason} = state) when not is_nil(reason),
    do: {:stop, {:shutdown, {:source_close, reason}}, state}

  defp finish_open(%{awaiting_open: nil} = state), do: {:noreply, state}

  defp finish_open(%{awaiting_open: from, admission: {:ok, acknowledgement}} = state) do
    GenServer.reply(from, {:ok, acknowledgement, state.slot_reservation})
    {:noreply, %{state | awaiting_open: nil}}
  end

  defp finish_open(%{awaiting_open: from, admission: {:error, error}} = state),
    do: reject_open(state, error, from)

  defp reject_open(state, error, from) do
    state = finish_source(state, {:error, error})
    GenServer.reply(from, {:error, error})
    {:stop, :normal, state}
  end

  @impl true
  def terminate(reason, state), do: finish_source(state, close_reason(reason))

  defp finish_source(state, reason) do
    stop_pull(state.puller)

    try do
      case state.handle do
        {:opened, handle} ->
          {module, options} = state.source
          module.close(handle, reason, options)

        :unopened ->
          :ok
      end
    rescue
      _exception -> :ok
    catch
      _kind, _reason -> :ok
    after
      stop_pull(state.source_owner || state.opening)
      Executor.release_reservation(state.open_reservation)
      Executor.release_reservation(state.slot_reservation)
    end

    %{
      state
      | handle: :unopened,
        source_owner: nil,
        opening: nil,
        puller: nil,
        open_reservation: nil,
        slot_reservation: nil
    }
  end

  defp reserve_slot(nil), do: {:ok, nil, nil}

  defp reserve_slot({executor, pool, limit}) do
    with {:ok, active} <- reserve(executor, pool, limit, "subscriptions") do
      case reserve(executor, {pool, :push_open}, limit + 1, "pendingSubscriptions") do
        {:ok, opening} ->
          {:ok, active, opening}

        {:error, _reason} = error ->
          :ok = Executor.release_reservation(active)
          error
      end
    end
  end

  defp reserve(executor, pool, limit, name) do
    case Executor.reserve_slot(executor, pool, limit, self()) do
      {:ok, _reservation} = reserved ->
        reserved

      {:error, :exhausted} ->
        {:error,
         %Error{
           code: -32_025,
           message: "Server subscription capacity exhausted",
           kind: :extension,
           data: %{"limit" => name, "max" => limit}
         }}
    end
  catch
    :exit, reason -> {:error, Error.internal("Request executor unavailable", reason)}
  end

  defp close_reason({:shutdown, {:source_close, reason}}), do: reason
  defp close_reason(reason), do: {:error, reason}

  defp stop_pull(nil), do: :ok

  defp stop_pull(puller) do
    monitor = Process.monitor(puller)
    Process.exit(puller, :kill)

    receive do
      {:DOWN, ^monitor, :process, ^puller, _reason} -> :ok
    end
  end

  defp start_pull(%{source: {module, options}, handle: {:opened, handle}} = state) do
    relay = self()
    descriptor = state.descriptor
    validator = state.validator

    spawn_link(fn ->
      item = source_next(module, handle, options, descriptor, validator)
      send(relay, {:push_item, self(), item})
    end)
  end

  defp source_next(module, handle, options, descriptor, validator) do
    module.next(handle, options)
    |> validate_item(descriptor, validator)
  rescue
    exception -> {:source_failed, exception}
  catch
    kind, reason -> {:source_failed, {kind, reason}}
  end

  defp validate_item({:event, event}, descriptor, validator) when is_map(event) do
    cursor = Map.get(event, "cursor")

    with true <- valid_cursor?(cursor),
         {:ok, _timestamp} <- Occurrence.validate(event, descriptor["payloadSchema"], validator) do
      cursor = copy_cursor(cursor)
      event = event |> Occurrence.shape(descriptor["name"]) |> Map.put("cursor", cursor)
      {:event, event, cursor}
    else
      _invalid -> :invalid
    end
  end

  defp validate_item({kind, cursor}, _descriptor, _validator) when kind in [:position, :gap] do
    if valid_cursor?(cursor), do: {kind, copy_cursor(cursor)}, else: :invalid
  end

  defp validate_item({kind, %Error{} = error}, _descriptor, _validator)
       when kind in [:error, :terminated],
       do: {kind, wire_error(error)}

  defp validate_item(:closed, _descriptor, _validator), do: :closed
  defp validate_item(_invalid, _descriptor, _validator), do: :invalid

  defp frame({:event, event, cursor}, state) do
    if compatible_cursor?(state.cursor, cursor) do
      {notification(state, "event", event), %{state | cursor: cursor}}
    else
      invalid_item(state)
    end
  end

  defp frame({:position, cursor}, state) do
    position_frame(state, cursor, "heartbeat", %{"cursor" => cursor})
  end

  defp frame({:gap, cursor}, state) do
    position_frame(state, cursor, "active", active(cursor, true, state.heartbeat_ms))
  end

  defp frame({:error, error}, state) do
    {notification(state, "error", %{"error" => error}), state}
  end

  defp frame({:terminated, error}, state) do
    {notification(state, "terminated", %{"error" => error}), %{state | done?: true}}
  end

  defp frame(:closed, state), do: {:closed, %{state | done?: true}}

  defp frame({:source_failed, cause}, state),
    do: {{:error, Error.internal("Events push source failed", cause)}, %{state | done?: true}}

  defp frame(_invalid, state), do: invalid_item(state)

  defp position_frame(state, cursor, method, params) do
    if compatible_cursor?(state.cursor, cursor) do
      {notification(state, method, params), %{state | cursor: cursor}}
    else
      invalid_item(state)
    end
  end

  defp notification(state, method, params) do
    {:ok,
     Event.extension(
       @extension_id,
       %{"name" => state.descriptor["name"]},
       {"notifications/events/#{method}", params}
     )}
  end

  defp active(cursor, truncated?, heartbeat_ms) do
    %{
      "cursor" => cursor,
      "truncated" => truncated? and not is_nil(cursor),
      "heartbeatMs" => heartbeat_ms
    }
  end

  defp wire_error(%Error{code: code, message: message, data: data} = error)
       when is_integer(code) and is_binary(message) and (is_nil(data) or is_map(data)) do
    error = Error.to_json_rpc(error)
    if JSONValue.valid_utf8?(error), do: error, else: generic_error()
  end

  defp wire_error(_error), do: generic_error()

  defp generic_error do
    Error.to_json_rpc(Error.internal("Events push source failed"))
  end

  defp compatible_cursor?(nil, cursor), do: is_nil(cursor)
  defp compatible_cursor?(_current, cursor), do: is_binary(cursor)

  defp valid_cursor?(nil), do: true
  defp valid_cursor?(cursor), do: is_binary(cursor) and String.valid?(cursor)

  defp copy_cursor(nil), do: nil
  defp copy_cursor(cursor), do: :binary.copy(cursor)

  defp initial_position(position, heartbeat_ms)
       when is_map(position) and not is_struct(position) do
    cursor = Map.get(position, "cursor")
    truncated? = Map.get(position, "truncated", false)

    if valid_cursor?(cursor) and is_boolean(truncated?) do
      cursor = copy_cursor(cursor)
      {cursor, {:ok, active(cursor, truncated?, heartbeat_ms)}}
    else
      initial_position(nil, heartbeat_ms)
    end
  end

  defp initial_position(_invalid, _heartbeat_ms),
    do: {nil, {:error, Error.internal("Invalid Events push initial position")}}

  defp invalid_item(state),
    do: {{:error, Error.internal("Invalid Events push item")}, %{state | done?: true}}
end
