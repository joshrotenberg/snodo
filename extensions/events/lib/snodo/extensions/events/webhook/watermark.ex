defmodule Snodo.Extensions.Events.Webhook.Watermark do
  @moduledoc """
  Tracks the cursor a webhook sender can safely give to a subscriber.

  Keep one tracker per live subscription. Track deliveries and record cursor
  checkpoints in upstream order. Acknowledge or permanently abandon each
  delivery by settling its reference. Completions may arrive in any order.
  The safe cursor advances when the deliveries covered by a checkpoint settle.

  The subscription owner serializes changes to the tracker. Use the latest
  cursor in refresh responses and when building a new webhook message.
  """

  @max_tracked 256

  defstruct [:cursor, order: :queue.new(), entries: %{}]

  @type cursor :: String.t() | nil
  @typep entry :: {:pending | :settled, cursor() | :unchanged}
  @opaque t :: %__MODULE__{
            cursor: cursor(),
            order: :queue.queue(reference()),
            entries: %{optional(reference()) => entry()}
          }

  @doc """
  Starts tracking from the initial upstream cursor.

  Use a nil cursor for a source without replay. Returns `{:error, :invalid_cursor}`
  for any value other than nil or a UTF-8 string.
  """
  @spec new(cursor()) :: {:ok, t()} | {:error, :invalid_cursor}
  def new(cursor) do
    if is_nil(cursor) or valid_cursor?(cursor),
      do: {:ok, %__MODULE__{cursor: cursor}},
      else: {:error, :invalid_cursor}
  end

  @doc "Returns the current safe-to-persist cursor."
  @spec cursor(t()) :: cursor()
  def cursor(%__MODULE__{} = tracker), do: tracker.cursor

  @doc """
  Records the next delivery in upstream order and returns its reference.

  At most 256 entries can be retained, including settled entries waiting
  behind an earlier delivery. At capacity returns `{:error, :delivery_limit}`.
  Dispatch admitted deliveries while registering a large batch. Retry
  admission after the pending prefix settles.
  """
  @spec track(t()) :: {:ok, reference(), t()} | {:error, :delivery_limit}
  def track(%__MODULE__{entries: entries}) when map_size(entries) >= @max_tracked,
    do: {:error, :delivery_limit}

  def track(%__MODULE__{} = tracker) do
    delivery = make_ref()
    order = :queue.in(delivery, tracker.order)
    entries = Map.put(tracker.entries, delivery, {:pending, :unchanged})
    {:ok, delivery, %{tracker | order: order, entries: entries}}
  end

  @doc """
  Records a checkpoint covering all deliveries tracked so far.

  Register a full batch before advancing to its resume cursor. A checkpoint
  from an empty batch can advance the safe cursor immediately when the queue
  is empty. Otherwise it waits for the deliveries ahead of it to settle.
  Replayable sources must supply UTF-8 strings and emit-only sources use nil.
  """
  @spec advance(t(), cursor()) :: {:ok, t()} | {:error, :invalid_cursor}
  def advance(%__MODULE__{} = tracker, position) do
    if compatible_cursor?(tracker.cursor, position),
      do: {:ok, record_position(tracker, position)},
      else: {:error, :invalid_cursor}
  end

  @doc """
  Settles an acknowledged or permanently abandoned delivery.

  Keep the reference pending while a retry remains possible. Repeated
  settlements and references from another tracker leave the cursor as it was.
  """
  @spec settle(t(), reference()) :: t()
  def settle(%__MODULE__{} = tracker, delivery) do
    case tracker.entries do
      %{^delivery => {:pending, position}} ->
        entries = Map.put(tracker.entries, delivery, {:settled, position})
        drain(%{tracker | entries: entries})

      _entries ->
        tracker
    end
  end

  defp record_position(tracker, position) do
    case :queue.peek_r(tracker.order) do
      :empty ->
        %{tracker | cursor: position}

      {:value, delivery} ->
        entries =
          Map.update!(tracker.entries, delivery, fn {status, _position} -> {status, position} end)

        %{tracker | entries: entries}
    end
  end

  defp drain(tracker) do
    with {{:value, delivery}, order} <- :queue.out(tracker.order),
         {:settled, position} <- Map.fetch!(tracker.entries, delivery) do
      entries = Map.delete(tracker.entries, delivery)
      cursor = if position == :unchanged, do: tracker.cursor, else: position
      drain(%{tracker | cursor: cursor, order: order, entries: entries})
    else
      _pending_or_empty -> tracker
    end
  end

  defp compatible_cursor?(nil, position), do: is_nil(position)
  defp compatible_cursor?(_cursor, position), do: valid_cursor?(position)

  defp valid_cursor?(position), do: is_binary(position) and String.valid?(position)
end
