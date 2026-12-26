defmodule Snodo.Extensions.Events.Wire do
  @moduledoc false

  @doc false
  def valid?(value) when is_binary(value), do: String.valid?(value)
  def valid?(value) when is_list(value), do: Enum.all?(value, &valid?/1)

  def valid?(value) when is_map(value) and not is_struct(value) do
    Enum.all?(value, fn {key, nested} ->
      is_binary(key) and String.valid?(key) and valid?(nested)
    end)
  end

  def valid?(value), do: Snodo.JSONValue.valid?(value)
end
