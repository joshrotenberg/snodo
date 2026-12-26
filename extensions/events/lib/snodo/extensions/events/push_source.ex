defmodule Snodo.Extensions.Events.PushSource do
  @moduledoc """
  An application source for an Events push subscription.

  `open/3` receives the validated arguments and full request context. It returns
  the initial cursor and a handle, or an error before the stream starts. The
  source owns replay semantics and applies `maxAgeMs` when it is supplied.
  Open promptly. If the request ends while opening, the extension releases a
  handle returned within 30 seconds after cancellation. Use the request
  cancellation token to stop setup and release partially acquired resources.

  `next/2` pulls one item from the handle. It may block while waiting for new
  data. The extension sends heartbeats while a pull is pending and keeps at
  most one pull in flight. `close/3` releases the handle after the stream
  ends and the pending pull has stopped.
  """

  alias Snodo.Context
  alias Snodo.Error
  alias Snodo.Subscription.Source

  @type cursor :: String.t() | nil
  @type item ::
          {:event, map()}
          | {:position, cursor()}
          | {:gap, cursor()}
          | {:error, Error.t()}
          | {:terminated, Error.t()}
          | :closed

  @doc "Opens a source and returns its initial position and handle."
  @callback open(request :: map(), Context.t(), options :: term()) ::
              {:ok, position :: map(), handle :: term()} | {:error, Error.t()}

  @doc "Returns the next event, cursor advancement, gap, error, or terminal signal."
  @callback next(handle :: term(), options :: term()) :: item()

  @doc "Releases a successfully opened handle. Return promptly."
  @callback close(handle :: term(), Source.close_reason(), options :: term()) :: term()
end
