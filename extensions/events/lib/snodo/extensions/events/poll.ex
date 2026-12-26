defmodule Snodo.Extensions.Events.Poll do
  @moduledoc false

  alias Snodo.Error
  alias Snodo.Extensions.Events.Catalog
  alias Snodo.Extensions.Events.Wire
  alias Snodo.Result
  alias Snodo.Transport.StreamableHTTP

  @default_next_poll_ms 30_000

  @doc false
  def validate_request(params) do
    name = Map.get(params, "name")
    arguments = Map.get(params, "arguments", %{})
    cursor = Map.get(params, "cursor")
    max_events = Map.get(params, "maxEvents", 1)
    max_age = Map.get(params, "maxAgeMs", 0)

    if is_binary(name) and byte_size(name) > 0 and is_map(arguments) and
         (is_nil(cursor) or is_binary(cursor)) and whole_number?(max_events, 1) and
         whole_number?(max_age, 0) do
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
    max_age = max_age(params, cursor)
    replay_floor = if is_integer(max_age), do: System.system_time(:millisecond) - max_age

    request = %{
      "name" => name,
      "arguments" => arguments,
      "cursor" => cursor,
      "maxEvents" => limit,
      "maxAgeMs" => max_age
    }

    with {:ok, event} <- Catalog.fetch(catalog, name, context),
         :ok <-
           StreamableHTTP.validate_parameter_headers(
             context.transport,
             arguments,
             event.parameter_mirrors
           ),
         :ok <- validate_arguments(validator, arguments, event.descriptor["inputSchema"]),
         :ok <- authorize(event, arguments, context),
         {:ok, batch} <- event.poll.(request, context) do
      result(batch, cursor, limit, event.descriptor, validator, replay_floor)
    end
  end

  defp whole_number?(value, minimum) when is_number(value),
    do: value >= minimum and trunc(value) == value

  defp whole_number?(_value, _minimum), do: false

  defp max_age(%{"maxAgeMs" => value}, cursor) when is_binary(cursor), do: trunc(value)
  defp max_age(_params, _cursor), do: nil

  defp authorize(event, arguments, context) do
    case event.authorize.(arguments, context) do
      :ok -> :ok
      :forbidden -> {:error, Error.authorization(-32_024, "Events poll forbidden")}
    end
  end

  defp validate_arguments(validator, arguments, schema) do
    case validator.validate(arguments, schema) do
      :ok -> :ok
      {:error, _reason} -> {:error, Error.invalid_params("Invalid Events arguments")}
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
      case occurrence_time(event, descriptor["payloadSchema"], validator) do
        {:ok, time} when is_integer(replay_floor) and time < replay_floor ->
          {:cont, {:ok, kept, true}}

        {:ok, _time} ->
          {:cont, {:ok, [shape_occurrence(event, descriptor["name"]) | kept], expired?}}

        :error ->
          {:halt, :error}
      end
    end)
  end

  defp occurrence_time(
         %{"eventId" => id, "timestamp" => timestamp, "data" => data} = event,
         schema,
         validator
       )
       when is_binary(id) and byte_size(id) > 0 and is_binary(timestamp) and is_map(data) do
    with {:ok, datetime, _offset} <- DateTime.from_iso8601(timestamp),
         true <- is_map(Map.get(event, "_meta", %{})) and Wire.valid?(event),
         :ok <- validator.validate(data, schema) do
      {:ok, DateTime.to_unix(datetime, :millisecond)}
    else
      _invalid -> :error
    end
  end

  defp occurrence_time(_event, _schema, _validator), do: :error

  defp shape_occurrence(event, name) do
    event
    |> Map.take(~w(eventId timestamp data _meta))
    |> Map.put("name", name)
  end

  defp invalid_batch, do: {:error, Error.internal("Invalid Events poll batch")}
end
