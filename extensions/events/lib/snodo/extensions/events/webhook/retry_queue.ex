defmodule Snodo.Extensions.Events.Webhook.RetryQueue do
  @moduledoc """
  Schedules bounded retries and tracks the safe cursor for one webhook lease.

  Keep one queue per live lease and serialize its state transitions in the
  subscription owner. Workers can run deliveries concurrently and report
  their results with the attempt reference from `take_due/2`. Use the
  original lease record when calling `Delivery.attempt/4` and discard the
  queue when that lease ends.

  The queue admits at most 256 tracked deliveries. It allows five attempts
  with delays of 5, 30, 120, and 300 seconds and a ten-minute window from the
  first attempt. Times are monotonic milliseconds. A caller that suspends
  delivery stops taking attempts and supplies an active-time clock that
  excludes time spent suspended.
  """

  alias Snodo.Extensions.Events.Webhook.{Delivery, Message, Watermark}
  alias Snodo.Extensions.Events.Webhook.SubscriptionStore.Record

  @retry_delays_ms [5_000, 30_000, 120_000, 300_000]
  @retry_window_ms 600_000

  @doc false
  def retry_policy, do: {@retry_delays_ms, @retry_window_ms}

  defmodule Entry do
    @moduledoc false
    @enforce_keys [:order, :delivery, :message, :due_at]
    defstruct [:order, :delivery, :message, :due_at, :deadline, attempts: 0]

    @type t :: %__MODULE__{
            order: non_neg_integer(),
            delivery: reference(),
            message: Message.t(),
            due_at: integer(),
            deadline: integer() | nil,
            attempts: non_neg_integer()
          }
  end

  @enforce_keys [:subscription_id, :event_name, :watermark]
  defstruct [:subscription_id, :event_name, :watermark, next_order: 0, waiting: %{}, running: %{}]

  @opaque t :: %__MODULE__{
            subscription_id: String.t(),
            event_name: String.t(),
            watermark: Watermark.t(),
            next_order: non_neg_integer(),
            waiting: %{optional(non_neg_integer()) => Entry.t()},
            running: %{optional(reference()) => Entry.t()}
          }

  @type decision ::
          :acknowledged
          | {:abandoned, :gone | :payload_too_large | :retry_exhausted}
          | {:retry_at, integer()}
          | {:failed, atom()}

  @doc "Starts a queue for the subscription at its initial upstream cursor."
  @spec new(Record.t(), Watermark.cursor()) :: {:ok, t()} | {:error, :invalid_cursor}
  def new(%Record{} = record, cursor) do
    with {:ok, watermark} <- Watermark.new(cursor) do
      {:ok,
       %__MODULE__{
         subscription_id: record.key.id,
         event_name: record.key.name,
         watermark: watermark
       }}
    end
  end

  @doc "Returns the safe cursor for a refresh response or a gap envelope."
  @spec cursor(t()) :: Watermark.cursor()
  def cursor(%__MODULE__{} = queue), do: Watermark.cursor(queue.watermark)

  @doc """
  Enqueues an occurrence of the subscribed event in upstream order,
  ready to send at `now`.

  The body is encoded with the current safe cursor. Every attempt for this
  occurrence reuses the same bytes and message ID. Returns
  `{:error, :delivery_limit}` if the watermark tracker is at capacity.
  """
  @spec enqueue(t(), map(), integer()) ::
          {:ok, t()}
          | {:error,
             :delivery_limit | :invalid_payload | :invalid_subscription_id | :payload_too_large}
  def enqueue(queue, occurrence, now \\ System.monotonic_time(:millisecond))

  def enqueue(%__MODULE__{event_name: name} = queue, %{"name" => name} = occurrence, now)
      when is_integer(now) and not is_map_key(occurrence, "type") do
    with {:ok, delivery, watermark} <- Watermark.track(queue.watermark),
         {:ok, message} <-
           Message.new(queue.subscription_id, Map.put(occurrence, "cursor", cursor(queue))) do
      order = queue.next_order
      entry = %Entry{order: order, delivery: delivery, message: message, due_at: now}
      waiting = Map.put(queue.waiting, order, entry)
      {:ok, %{queue | watermark: watermark, waiting: waiting, next_order: order + 1}}
    end
  end

  def enqueue(%__MODULE__{}, _occurrence, _now), do: {:error, :invalid_payload}

  @doc """
  Records an upstream checkpoint covering all occurrences registered so far.

  Record a batch cursor after enqueuing its last occurrence. During a quiet
  batch, record the cursor even if earlier deliveries are still pending.
  """
  @spec advance(t(), Watermark.cursor()) :: {:ok, t()} | {:error, :invalid_cursor}
  def advance(%__MODULE__{} = queue, position) do
    with {:ok, watermark} <- Watermark.advance(queue.watermark, position) do
      {:ok, %{queue | watermark: watermark}}
    end
  end

  @doc """
  Takes the earliest due message and reserves an attempt reference.

  `{:waiting, time, queue}` gives the next scheduled time. A nil time
  means that no work or deadline is currently scheduled. Return the result
  of a ready attempt to `complete/4`. An overdue delivery is abandoned and
  settled. Its attempt reference is returned if a worker still owns it.
  """
  @spec take_due(t(), integer()) ::
          {:ready, reference(), Message.t(), t()}
          | {:waiting, integer() | nil, t()}
          | {:abandoned, :retry_exhausted, reference() | nil, t()}
  def take_due(%__MODULE__{} = queue, now \\ System.monotonic_time(:millisecond))
      when is_integer(now) do
    running = Enum.min_by(queue.running, &deadline_order/1, fn -> nil end)

    case running do
      {attempt, %Entry{deadline: deadline} = entry} when deadline <= now ->
        queue = %{queue | running: Map.delete(queue.running, attempt)}
        {:abandoned, :retry_exhausted, attempt, settle(queue, entry)}

      {_attempt, %Entry{deadline: deadline}} ->
        take_waiting(queue, now, deadline)

      nil ->
        take_waiting(queue, now, nil)
    end
  end

  @doc """
  Applies a `Delivery.attempt/4` outcome to an outstanding attempt.

  An acknowledgement or abandonment settles the watermark entry. A retry
  leaves it pending. Terminal outcomes identify loss to the caller so
  it can signal a gap for a replayable source when appropriate.
  The owner monitors its workers and can report a retryable timeout
  when a worker exits without an outcome. The queue settles outstanding
  attempts at the elapsed deadline if no result arrives.
  Unknown or repeated references return `{:error, :unknown_attempt}`.
  """
  @spec complete(t(), reference(), Delivery.worker_outcome(), integer()) ::
          {:ok, decision(), t()} | {:error, :unknown_attempt}
  def complete(
        %__MODULE__{} = queue,
        attempt,
        outcome,
        now \\ System.monotonic_time(:millisecond)
      )
      when is_integer(now) do
    case Map.pop(queue.running, attempt) do
      {nil, _running} ->
        {:error, :unknown_attempt}

      {entry, running} ->
        finish(%{queue | running: running}, entry, outcome, now)
    end
  end

  @doc false
  @spec deadline(t(), reference()) :: integer()
  def deadline(%__MODULE__{} = queue, attempt), do: Map.fetch!(queue.running, attempt).deadline

  defp take_waiting(queue, now, running_deadline) do
    next = Enum.min_by(queue.waiting, &due_order/1, fn -> nil end)

    case next do
      nil ->
        {:waiting, running_deadline, queue}

      {_order, %Entry{due_at: due_at}} when due_at > now ->
        {:waiting, earlier(due_at, running_deadline), queue}

      {order, entry} ->
        take(%{queue | waiting: Map.delete(queue.waiting, order)}, entry, now)
    end
  end

  defp due_order({order, entry}), do: {entry.due_at, order}
  defp deadline_order({_attempt, entry}), do: {entry.deadline, entry.order}
  defp earlier(time, nil), do: time
  defp earlier(time, deadline), do: min(time, deadline)

  defp take(queue, %Entry{deadline: deadline} = entry, now)
       when is_integer(deadline) and now >= deadline,
       do: {:abandoned, :retry_exhausted, nil, settle(queue, entry)}

  defp take(queue, entry, now) do
    attempt = make_ref()

    entry = %{
      entry
      | attempts: entry.attempts + 1,
        deadline: entry.deadline || now + @retry_window_ms
    }

    running = Map.put(queue.running, attempt, entry)
    {:ready, attempt, entry.message, %{queue | running: running}}
  end

  defp finish(queue, %Entry{deadline: deadline} = entry, _outcome, now) when now >= deadline,
    do: {:ok, {:abandoned, :retry_exhausted}, settle(queue, entry)}

  defp finish(queue, entry, :acknowledged, _now),
    do: {:ok, :acknowledged, settle(queue, entry)}

  defp finish(queue, entry, {:abandon, reason}, _now),
    do: {:ok, {:abandoned, reason}, settle(queue, entry)}

  defp finish(queue, entry, {:retry, _reason}, now), do: retry(queue, entry, now)
  defp finish(queue, entry, {:error, :store_unavailable}, now), do: retry(queue, entry, now)

  defp finish(queue, entry, {:error, reason}, _now),
    do: {:ok, {:failed, reason}, settle(queue, entry)}

  defp retry(queue, entry, now) do
    with delay when is_integer(delay) <- Enum.at(@retry_delays_ms, entry.attempts - 1),
         due_at = now + delay,
         true <- due_at < entry.deadline do
      waiting = Map.put(queue.waiting, entry.order, %{entry | due_at: due_at})
      {:ok, {:retry_at, due_at}, %{queue | waiting: waiting}}
    else
      _exhausted -> {:ok, {:abandoned, :retry_exhausted}, settle(queue, entry)}
    end
  end

  defp settle(queue, entry),
    do: %{queue | watermark: Watermark.settle(queue.watermark, entry.delivery)}
end
