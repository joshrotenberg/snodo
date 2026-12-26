defmodule Snodo.Extensions.Events.Poll do
  @moduledoc false

  alias Snodo.Error
  alias Snodo.Extensions.Events.Occurrence
  alias Snodo.Extensions.Events.Request
  alias Snodo.Result

  @default_next_poll_ms 30_000

  @doc false
  def validate_request(params) do
    if Request.valid?(params) and Request.whole_number?(Map.get(params, "maxEvents", 1), 1) do
      :ok
    else
      {:error, Error.invalid_params("Invalid Events poll parameters")}
    end
  end

  @doc false
  def run(catalog, %{"name" => name} = params, context, max_events, validator) do
    arguments = Map.get(params, "arguments", %{})
    cursor = Map.get(params, "cursor")
    limit = min(trunc(Map.get(params, "maxEvents", max_events)), max_events)
    max_age = Request.max_age(params, cursor)
    replay_floor = if is_integer(max_age), do: System.system_time(:millisecond) - max_age

    request = %{
      "name" => name,
      "arguments" => arguments,
      "cursor" => cursor,
      "maxEvents" => limit,
      "maxAgeMs" => max_age
    }

    with {:ok, descriptor, poll} <-
           Request.admit(catalog, name, arguments, context, :poll, validator),
         {:ok, batch} <- poll.(request, context) do
      result(batch, cursor, limit, descriptor, validator, replay_floor)
    end
  end

  defp result(
         %{"events" => events, "cursor" => next} = batch,
         cursor,
         limit,
         descriptor,
         validator,
         replay_floor
       )
       when is_list(events) and is_binary(next) do
    more? = Map.get(batch, "hasMore", false)
    truncated? = Map.get(batch, "truncated", false)
    next_poll_ms = Map.get(batch, "nextPollMs", @default_next_poll_ms)

    with true <- String.valid?(next) and length(events) <= limit,
         true <- is_boolean(more?) and is_boolean(truncated?),
         true <- is_integer(next_poll_ms) and next_poll_ms >= 0,
         true <- valid_position?(cursor, next, events, more? or truncated?),
         {:ok, kept, expired?} <- occurrences(events, descriptor, validator, replay_floor) do
      {:ok,
       Result.structured(%{
         "resultType" => "complete",
         "events" => Enum.reverse(kept),
         "cursor" => next,
         "hasMore" => more?,
         "truncated" => truncated? or expired?,
         "nextPollMs" => next_poll_ms
       })}
    else
      _invalid -> invalid_batch()
    end
  end

  defp result(_batch, _cursor, _limit, _descriptor, _validator, _replay_floor),
    do: invalid_batch()

  defp valid_position?(nil, _next, events, gap_or_backlog?),
    do: events == [] and not gap_or_backlog?

  defp valid_position?(cursor, next, events, gap_or_backlog?),
    do: cursor != next or (events == [] and not gap_or_backlog?)

  defp occurrences(events, descriptor, validator, replay_floor) do
    Enum.reduce_while(events, {:ok, [], false}, fn event, {:ok, kept, expired?} ->
      case Occurrence.validate(event, descriptor["payloadSchema"], validator) do
        {:ok, time} when is_integer(replay_floor) and time < replay_floor ->
          {:cont, {:ok, kept, true}}

        {:ok, _time} ->
          {:cont, {:ok, [Occurrence.shape(event, descriptor["name"]) | kept], expired?}}

        :error ->
          {:halt, :error}
      end
    end)
  end

  defp invalid_batch, do: {:error, Error.internal("Invalid Events poll batch")}
end
