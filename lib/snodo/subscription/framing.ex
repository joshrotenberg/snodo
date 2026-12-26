defmodule Snodo.Subscription.Framing do
  @moduledoc """
  Notification framing for an extension-owned request stream.

  A formatter receives the source handle and the retained request context.
  It supplies a notification method and parameters. `Snodo.Subscription`
  adds the JSON-RPC envelope and the parent request ID.
  """

  alias Snodo.Context
  alias Snodo.Error
  alias Snodo.Subscription.Event

  @type notification :: {String.t(), map()}

  @doc "Shapes the first notification before the source is pulled."
  @callback acknowledgement(handle :: term(), Context.t()) :: notification() | {:error, Error.t()}

  @doc "Shapes one event or drops it while continuing the stream."
  @callback notification(Event.t(), handle :: term(), Context.t()) ::
              notification() | :drop | {:error, Error.t()}
end
