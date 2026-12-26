defmodule Snodo.Extensions.Events.Occurrence do
  @moduledoc false

  alias Snodo.JSONValue

  def validate(
        %{"eventId" => id, "timestamp" => timestamp, "data" => data} = event,
        schema,
        validator
      )
      when is_binary(id) and byte_size(id) > 0 and is_binary(timestamp) and is_map(data) do
    with {:ok, datetime, _offset} <- DateTime.from_iso8601(timestamp),
         true <- is_map(Map.get(event, "_meta", %{})) and JSONValue.valid_utf8?(event),
         :ok <- validator.validate(data, schema) do
      {:ok, DateTime.to_unix(datetime, :millisecond)}
    else
      _invalid -> :error
    end
  end

  def validate(_event, _schema, _validator), do: :error

  def shape(event, name) do
    event
    |> Map.take(~w(eventId timestamp data _meta))
    |> Map.put("name", name)
  end
end
