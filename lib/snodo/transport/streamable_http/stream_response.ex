defmodule Snodo.Transport.StreamableHTTP.StreamResponse do
  @moduledoc """
  A transport-server-agnostic long-lived SSE response descriptor.

  Embedding HTTP stacks write the headers and acknowledgement, then use the
  contained `Snodo.Subscription` lifecycle API to pull and shape events.
  A `keepalive_ms` of `:infinity` leaves heartbeat messages to the source.
  """

  alias Snodo.Subscription

  @type headers :: [{String.t(), String.t()}]
  @type t :: %__MODULE__{
          status: pos_integer(),
          headers: headers(),
          keepalive_ms: pos_integer() | :infinity,
          subscription: Subscription.t()
        }

  @enforce_keys [:subscription]
  defstruct status: 200,
            headers: [
              {"content-type", "text/event-stream"},
              {"cache-control", "no-cache"},
              {"x-accel-buffering", "no"}
            ],
            keepalive_ms: 15_000,
            subscription: nil
end
