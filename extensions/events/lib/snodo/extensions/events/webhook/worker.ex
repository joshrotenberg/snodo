defmodule Snodo.Extensions.Events.Webhook.Worker do
  @moduledoc """
  Owns the retry queue and delivery tasks for one live webhook lease.

  Start the worker under supervision on the store's node after admission
  and feed occurrences and cursor checkpoints from the source. Each lease
  has at most one worker, with one attempt running at a time. Store
  deletion or expiry stops the worker and cancels any running attempt.
  """

  use GenServer, restart: :temporary

  alias Snodo.Extensions.Events.Webhook.{Delivery, RetryQueue, SubscriptionStore, Watermark}
  alias Snodo.Extensions.Events.Webhook.SubscriptionStore.Record

  @attempt_timeout_ms 5_000
  @initial_delivery_status %{"active" => true, "lastDeliveryAt" => nil, "lastError" => nil}
  @delivery_error_reasons [:connection_refused, :timeout, :tls_error, :http_4xx, :http_5xx]

  @doc """
  Starts a temporary supervised worker.

  Requires `:store`, `:record`, `:authorize`, and `:send`. The two
  callbacks follow `Delivery.attempt/4`. The sender propagates worker task
  cancellation to its HTTP operation. `:cursor` is the initial source
  cursor and defaults to nil. `:observer`, when set, receives
  `{:snodo_webhook_delivery, worker, decision}` after each attempt.
  `:attempt_timeout_ms` defaults to 5,000 and accepts 1 through 60,000.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    {server_opts, opts} = Keyword.split(opts, [:name])
    GenServer.start_link(__MODULE__, opts, server_opts)
  end

  @doc "Queues an occurrence. At capacity returns `{:error, :delivery_limit}`."
  @spec enqueue(GenServer.server(), map()) :: :ok | {:error, atom()}
  def enqueue(worker, occurrence), do: GenServer.call(worker, {:enqueue, occurrence})

  @doc "Records a source checkpoint after the last occurrence in its batch."
  @spec checkpoint(GenServer.server(), Watermark.cursor()) :: :ok | {:error, :invalid_cursor}
  def checkpoint(worker, cursor), do: GenServer.call(worker, {:checkpoint, cursor})

  @doc "Returns the safe cursor for a subscribe or refresh response."
  @spec cursor(GenServer.server()) :: Watermark.cursor()
  def cursor(worker), do: GenServer.call(worker, :cursor)

  @doc false
  @spec refresh_snapshot(GenServer.server()) :: {Watermark.cursor(), map()}
  def refresh_snapshot(worker), do: GenServer.call(worker, :refresh_snapshot)

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    store = Keyword.fetch!(opts, :store)
    record = Keyword.fetch!(opts, :record)
    authorize = Keyword.fetch!(opts, :authorize)
    send = Keyword.fetch!(opts, :send)
    observer = Keyword.get(opts, :observer)
    timeout = Keyword.get(opts, :attempt_timeout_ms, @attempt_timeout_ms)

    with true <- valid_options?(record, authorize, send, observer, timeout),
         {:ok, queue} <- RetryQueue.new(record, Keyword.get(opts, :cursor)),
         {:ok, store_pid, active?} <- attach(store, record) do
      {:ok,
       %{
         store_pid: store_pid,
         store_monitor: Process.monitor(store_pid),
         record: record,
         active?: active?,
         queue: queue,
         delivery_status: @initial_delivery_status,
         delivery: [authorize: authorize, send: send],
         observer: observer,
         timeout: timeout,
         worker: nil,
         wake: nil
       }}
    else
      false -> {:stop, :invalid_options}
      :not_found -> {:stop, :inactive_subscription}
      {:error, reason} -> {:stop, reason}
    end
  end

  @impl true
  def handle_call({:enqueue, occurrence}, _from, state) do
    case RetryQueue.enqueue(state.queue, occurrence) do
      {:ok, queue} -> {:reply, :ok, %{state | queue: queue}, {:continue, :drive}}
      {:error, _reason} = error -> {:reply, error, state}
    end
  end

  def handle_call({:checkpoint, cursor}, _from, state) do
    case RetryQueue.advance(state.queue, cursor) do
      {:ok, queue} -> {:reply, :ok, %{state | queue: queue}}
      {:error, _reason} = error -> {:reply, error, state}
    end
  end

  def handle_call(:cursor, _from, state), do: {:reply, RetryQueue.cursor(state.queue), state}

  def handle_call(:refresh_snapshot, _from, state) do
    {:reply, {RetryQueue.cursor(state.queue), state.delivery_status}, state}
  end

  @impl true
  def handle_continue(:drive, state), do: {:noreply, drive(state)}

  @impl true
  def handle_info({:timeout, wake, :due}, %{wake: wake} = state) do
    {:noreply, drive(%{state | wake: nil})}
  end

  def handle_info(
        {:snodo_webhook_lease_active, store_pid, lease},
        %{store_pid: store_pid, record: %Record{lease: lease}} = state
      ) do
    {:noreply, %{state | active?: true}, {:continue, :drive}}
  end

  def handle_info(
        {:snodo_webhook_lease_closed, store_pid, lease},
        %{
          store_pid: store_pid,
          record: %Record{lease: lease}
        } = state
      ) do
    {:stop, :normal, state}
  end

  def handle_info({:DOWN, monitor, :process, _pid, _reason}, %{store_monitor: monitor} = state) do
    {:stop, :normal, state}
  end

  def handle_info({ref, outcome}, %{worker: %{task: %Task{ref: ref}}} = state) do
    Process.demonitor(ref, [:flush])
    finish(state, outcome)
  end

  def handle_info(
        {:DOWN, ref, :process, _pid, _reason},
        %{worker: %{task: %Task{ref: ref}}} = state
      ),
      do: finish(state, {:retry, :connection_refused})

  def handle_info({:timeout, timer, :attempt}, %{worker: %{timer: timer, task: task}} = state) do
    case Task.shutdown(task, :brutal_kill) do
      {:ok, outcome} -> finish(state, outcome)
      _stopped -> finish(state, {:retry, :timeout})
    end
  end

  def handle_info(_stale, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, %{worker: %{task: task}}), do: Task.shutdown(task, :brutal_kill)
  def terminate(_reason, _state), do: :ok

  defp valid_options?(record, authorize, send, observer, timeout) do
    is_struct(record, Record) and is_function(authorize, 1) and is_function(send, 2) and
      (is_nil(observer) or is_pid(observer)) and timeout in 1..60_000
  end

  defp attach(store, record) do
    SubscriptionStore.attach(store, record)
  catch
    :exit, {_reason, {GenServer, :call, _args}} -> {:error, :store_unavailable}
  end

  defp drive(%{active?: false} = state), do: state

  defp drive(%{worker: nil} = state) do
    cancel_timer(state.wake)
    state = %{state | wake: nil}
    now = System.monotonic_time(:millisecond)

    case RetryQueue.take_due(state.queue, now) do
      {:ready, attempt, message, queue} ->
        start_attempt(%{state | queue: queue}, attempt, message)

      {:waiting, nil, queue} ->
        %{state | queue: queue}

      {:waiting, due_at, queue} ->
        timer = :erlang.start_timer(max(0, due_at - now), self(), :due)
        %{state | queue: queue, wake: timer}

      {:abandoned, :retry_exhausted, _attempt, queue} ->
        notify(state, {:abandoned, :retry_exhausted})
        drive(%{state | queue: queue})
    end
  end

  defp drive(state), do: state

  defp start_attempt(state, attempt, message) do
    now = System.monotonic_time(:millisecond)
    remaining = RetryQueue.deadline(state.queue, attempt) - now

    if remaining > 0 do
      launch(state, attempt, message, min(state.timeout, remaining))
    else
      {:ok, decision, queue} = RetryQueue.complete(state.queue, attempt, {:retry, :timeout}, now)
      notify(state, decision)
      drive(%{state | queue: queue})
    end
  end

  defp launch(
         %{store_pid: store, record: record, delivery: delivery} = state,
         attempt,
         message,
         timeout
       ) do
    timer = :erlang.start_timer(timeout, self(), :attempt)
    task = Task.async(fn -> Delivery.attempt_for_worker(store, record, message, delivery) end)
    %{state | worker: %{attempt: attempt, task: task, timer: timer}}
  end

  defp finish(%{worker: worker} = state, {:error, :forbidden}) do
    # Authorization denial ends the lease independently of the retry deadline.
    cancel_timer(worker.timer)
    revoke_denied_lease(state)
    notify(state, {:failed, :forbidden})
    {:stop, :normal, %{state | worker: nil}}
  end

  defp finish(%{worker: worker} = state, outcome) do
    cancel_timer(worker.timer)
    {:ok, decision, queue} = RetryQueue.complete(state.queue, worker.attempt, outcome)
    notify(state, decision)
    status = record_delivery(state.delivery_status, outcome)
    state = %{state | queue: queue, worker: nil, delivery_status: status}

    case decision do
      {:failed, :inactive_subscription} ->
        {:stop, :normal, state}

      _decision ->
        {:noreply, state, {:continue, :drive}}
    end
  end

  defp revoke_denied_lease(%{store_pid: store, record: record}) do
    # The store removes only this worker's lease. The worker closes below.
    SubscriptionStore.revoke_worker_lease(store, record)
  catch
    :exit, {_reason, {GenServer, :call, _args}} -> :not_found
  end

  defp record_delivery(_status, :acknowledged) do
    Map.put(@initial_delivery_status, "lastDeliveryAt", timestamp())
  end

  defp record_delivery(status, {:abandon, reason}) when reason in [:gone, :payload_too_large],
    do: record_failure(status, :http_4xx)

  defp record_delivery(status, {:retry, reason}) when reason in @delivery_error_reasons,
    do: record_failure(status, reason)

  defp record_delivery(status, _outcome), do: status

  defp record_failure(status, reason) do
    status
    |> Map.put("lastError", Atom.to_string(reason))
    |> Map.put_new_lazy("failedSince", &timestamp/0)
  end

  defp timestamp, do: DateTime.utc_now() |> DateTime.to_iso8601()

  defp cancel_timer(nil), do: :ok
  defp cancel_timer(timer), do: Process.cancel_timer(timer)

  defp notify(%{observer: nil}, _decision), do: :ok

  defp notify(%{observer: observer}, decision),
    do: send(observer, {:snodo_webhook_delivery, self(), decision})
end
