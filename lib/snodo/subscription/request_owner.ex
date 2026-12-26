defmodule Snodo.Subscription.RequestOwner do
  @moduledoc false

  # A request can open a source and exit without handing it to a stream.
  # Monitor the serving process but let it end an individual request without
  # closing its connection.
  def start(connection) do
    spawn(fn ->
      monitor = Process.monitor(connection)

      receive do
        {:DOWN, ^monitor, :process, ^connection, _reason} -> :ok
      end
    end)
  end

  def stop(owner, reason \\ :shutdown)
  def stop(nil, _reason), do: :ok

  def stop(owner, reason) do
    Process.exit(owner, reason)
    :ok
  end
end
