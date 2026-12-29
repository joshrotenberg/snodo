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

    with {:ok, descriptor, {mode, poll}} <-
           Request.admit(catalog, name, arguments, context, :poll, validator),
         {source_request, source_floor} = source_window(mode, request, replay_floor),
         {:ok, batch} <- poll.(source_request, context) do
      result(batch, {mode, source_request["cursor"]}, limit, descriptor, validator, source_floor)
    end
  end

  defp source_window(:live, request, _replay_floor),
    do: {%{request | "cursor" => nil, "maxAgeMs" => nil}, nil}

  defp source_window(:replay, request, replay_floor), do: {request, replay_floor}

  defp result(
         %{"events" => events} = batch,
         position,
         limit,
         descriptor,
         validator,
         replay_floor
       )
       when is_list(events) do
    next = Map.get(batch, "cursor")
    more? = Map.get(batch, "hasMore", false)
    truncated? = Map.get(batch, "truncated", false)
    next_poll_ms = Map.get(batch, "nextPollMs", @default_next_poll_ms)

    with true <- length(events) <= limit,
         true <- is_boolean(more?) and is_boolean(truncated?),
         true <- is_integer(next_poll_ms) and next_poll_ms >= 0,
         true <- valid_position?(position, next, events, more?, truncated?),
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

  defp result(_batch, _position, _limit, _descriptor, _validator, _replay_floor),
    do: invalid_batch()

  defp valid_position?({:live, nil}, nil, _events, _more?, false), do: true

  defp valid_position?({:replay, nil}, next, events, false, false) when is_binary(next),
    do: String.valid?(next) and events == []

  defp valid_position?({:replay, cursor}, next, events, more?, truncated?)
       when is_binary(cursor) and is_binary(next),
       do:
         String.valid?(next) and
           (cursor != next or (events == [] and not more? and not truncated?))

  defp valid_position?(_position, _next, _events, _more?, _truncated?), do: false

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
