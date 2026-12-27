defmodule Snodo.Extensions.Events.Webhook.RouteOutcome do
  @moduledoc false

  @enforce_keys [:table, :deadline]
  defstruct [:table, :deadline]

  def new(timeout_ms) do
    %__MODULE__{
      table: :ets.new(__MODULE__, [:set, :public]),
      deadline: System.monotonic_time(:millisecond) + timeout_ms
    }
  end

  # A successful store mutation and a route timeout compete for one entry.
  # The table belongs to the request and contains only the result needed on
  # the wire or a worker PID. No lease records or signing secrets go in it.
  def commit(%__MODULE__{table: table}, result) do
    :ets.insert_new(table, {:outcome, {:committed, self(), result}})
  rescue
    ArgumentError -> false
  end

  def resolve(%__MODULE__{table: table}, fallback) do
    :ets.insert_new(table, {:outcome, :cancelled})

    case :ets.lookup_element(table, :outcome, 2) do
      {:committed, store, result} ->
        if Process.alive?(store), do: result, else: {:error, :store_unavailable}

      :cancelled ->
        fallback
    end
  end

  def close(%__MODULE__{table: table}), do: :ets.delete(table)
end
