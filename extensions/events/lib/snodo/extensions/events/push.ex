defmodule Snodo.Extensions.Events.Push do
  @moduledoc false

  @behaviour Snodo.Subscription.Source
  @behaviour Snodo.Subscription.Framing

  alias Snodo.Error
  alias Snodo.Extensions.Events.Push.Relay
  alias Snodo.Extensions.Events.Request
  alias Snodo.Result
  alias Snodo.Subscription
  alias Snodo.Subscription.Event

  @min_heartbeat_ms 1_000
  @max_heartbeat_ms 30_000

  def validate_request(params) do
    if Request.valid?(params) and
         Request.whole_number?(Map.get(params, "heartbeatMs", @max_heartbeat_ms), 1) do
      :ok
    else
      {:error, Error.invalid_params("Invalid Events stream parameters")}
    end
  end

  def run(catalog, %{"name" => name} = params, context, validator) do
    arguments = Map.get(params, "arguments", %{})

    with {:ok, descriptor, source} <-
           Request.admit(catalog, name, arguments, context, :push, validator),
         opts = %{source: source, descriptor: descriptor, validator: validator},
         {:ok, stream} <- Subscription.open_request({__MODULE__, opts}, __MODULE__, context),
         :ok <- Relay.adopt(stream.handle.relay) do
      {:ok, Result.subscription(%{stream | slot_reservation: stream.handle.slot_reservation})}
    end
  end

  @impl Snodo.Subscription.Source
  def open(filter, context, config) do
    params = context.request_params
    cursor = Map.get(params, "cursor")
    heartbeat_ms = grant(params)

    request = %{
      "name" => config.descriptor["name"],
      "arguments" => Map.get(params, "arguments", %{}),
      "cursor" => cursor,
      "maxAgeMs" => Request.max_age(params, cursor),
      "heartbeatMs" => heartbeat_ms
    }

    with {:ok, relay, acknowledgement, slot_reservation} <- Relay.open(config, request, context) do
      {:ok, filter,
       %{relay: relay, acknowledgement: acknowledgement, slot_reservation: slot_reservation}}
    end
  end

  @impl Snodo.Subscription.Source
  def next(%{relay: relay}, _config), do: Relay.next(relay)

  @impl Snodo.Subscription.Source
  def close(%{relay: relay}, reason, _config), do: Relay.stop(relay, reason)

  @impl Snodo.Subscription.Framing
  def acknowledgement(%{acknowledgement: params}, _context),
    do: {"notifications/events/active", params}

  @impl Snodo.Subscription.Framing
  def notification(%Event{payload: {method, params}}, _handle, _context), do: {method, params}

  defp grant(params) do
    params
    |> Map.get("heartbeatMs", @max_heartbeat_ms)
    |> trunc()
    |> max(@min_heartbeat_ms)
    |> min(@max_heartbeat_ms)
  end
end
