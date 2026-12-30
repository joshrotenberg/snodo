defmodule Snodo.Extensions.Events.Webhook.RouteOutcome do
  @moduledoc false

  alias Snodo.Cancellation

  @enforce_keys [:table, :deadline]
  defstruct [:table, :deadline, retirement_retry?: false]

  def new(timeout_ms) do
    %__MODULE__{
      table: :ets.new(__MODULE__, [:set, :public]),
      deadline: System.monotonic_time(:millisecond) + timeout_ms
    }
  end

  # Keep the token available to the caller if the route task has to be
  # stopped while waiting on a worker or the store.
  def track_retirement(%__MODULE__{table: table}, marker) do
    :ets.insert(table, {:retirement, marker})
  rescue
    ArgumentError -> false
  end

  def retired?(%__MODULE__{table: table}) do
    with [{:retirement, marker}] <- :ets.lookup(table, :retirement),
         {:ok, token} <- Cancellation.normalize(marker) do
      Cancellation.cancelled?(token)
    else
      _missing -> false
    end
  end

  # A successful store mutation and a route timeout compete for one entry.
  # The receipt contains the wire result or a bounded status from the store.
  # No lease records or signing secrets go in the request-owned table.
  def commit(%__MODULE__{table: table}, result) do
    :ets.insert_new(table, {:outcome, {:committed, self(), result}})
  rescue
    ArgumentError -> false
  end

  def commit_before_deadline(outcome, result) do
    System.monotonic_time(:millisecond) < outcome.deadline and commit(outcome, result)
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
