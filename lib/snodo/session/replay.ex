defmodule Snodo.Session.Replay do
  @moduledoc false

  defstruct [:stream_id, :config, next: 0, events: []]

  @type config :: %{max_events: pos_integer(), max_bytes: pos_integer(), ttl_ms: pos_integer()}
  @type frame :: {String.t(), binary()}
  @type entry :: {frame(), integer()}
  @type t :: %__MODULE__{
          stream_id: String.t(),
          config: config(),
          next: non_neg_integer(),
          events: [entry()]
        }

  @defaults [max_events: 64, max_bytes: 262_144, ttl_ms: 60_000]

  @spec options!(term()) :: config() | nil
  def options!(false), do: nil
  def options!(true), do: Map.new(@defaults)

  def options!(opts) when is_list(opts) do
    opts = Keyword.validate!(opts, @defaults)

    Enum.each(opts, fn {key, value} ->
      unless is_integer(value) and value > 0,
        do: raise(ArgumentError, ":event_replay #{inspect(key)} must be a positive integer")
    end)

    Map.new(opts)
  end

  def options!(_other),
    do: raise(ArgumentError, ":event_replay must be a boolean or keyword list")

  @spec start(config(), integer()) :: {t(), frame()}
  def start(config, now) do
    stream_id = Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)
    append(%__MODULE__{stream_id: stream_id, config: config}, "", now)
  end

  @spec append(t(), binary(), integer()) :: {t(), frame()}
  def append(replay, json, now) do
    id = replay.stream_id <> "." <> Integer.to_string(replay.next)
    frame = {id, json}
    config = replay.config
    expires = now + config.ttl_ms

    events =
      if byte_size(json) <= config.max_bytes do
        retain([{frame, expires} | replay.events], config.max_events, config.max_bytes, now)
      else
        # Keep only the oversized event's cursor. No older cursor can request
        # its missing payload, and newer events can still be replayed after it.
        [{{id, ""}, expires}]
      end

    {%{replay | events: events, next: replay.next + 1}, frame}
  end

  @spec after_cursor(t(), String.t(), integer()) :: {:ok, t(), [frame()]} | {:error, t()}
  def after_cursor(replay, cursor, now) do
    replay = prune(replay, now)

    case Enum.split_while(replay.events, fn {{id, _json}, _expires} -> id != cursor end) do
      {_later, []} ->
        {:error, replay}

      {later, [_cursor | _older]} ->
        frames = Enum.reduce(later, [], fn {frame, _expires}, acc -> [frame | acc] end)
        {:ok, replay, frames}
    end
  end

  @spec prune(t(), integer()) :: t()
  def prune(replay, now) do
    events = Enum.take_while(replay.events, fn {_frame, expiry} -> expiry > now end)
    %{replay | events: events}
  end

  @spec next_expiry(t() | nil) :: integer() | nil
  def next_expiry(nil), do: nil

  def next_expiry(replay) do
    case List.last(replay.events) do
      nil -> nil
      {_frame, expiry} -> expiry
    end
  end

  defp retain([{{_id, json}, expires} = event | older], count, bytes, now)
       when count > 0 and byte_size(json) <= bytes and expires > now do
    [event | retain(older, count - 1, bytes - byte_size(json), now)]
  end

  # The cursor just before the retained payloads lets a client request the
  # whole suffix without spending a payload slot on the cursor itself.
  defp retain([{{id, _json}, expires} | _older], _count, _bytes, now) when expires > now,
    do: [{{id, ""}, expires}]

  defp retain(_events, _count, _bytes, _now), do: []
end
