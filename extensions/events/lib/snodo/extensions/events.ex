defmodule Snodo.Extensions.Events do
  @moduledoc """
  Poll, push, and opt-in webhook delivery for MCP Events on protocol 2026-07-28.

  Install the entry returned by `extension/1` on a runtime. The catalog
  advertises event types, and the application owns their data, authorization
  and cursor semantics. See the package README for the source contract.
  """

  @behaviour Snodo.Extension

  alias Snodo.Context
  alias Snodo.Error
  alias Snodo.Extension.Method
  alias Snodo.Extensions.Events.Catalog
  alias Snodo.Extensions.Events.Poll
  alias Snodo.Extensions.Events.Push
  alias Snodo.Extensions.Events.Request
  alias Snodo.Extensions.Events.Webhook.Routes
  alias Snodo.JSONValue
  alias Snodo.Pagination
  alias Snodo.Subscription.Event, as: SubscriptionEvent

  @version "2026-07-28"
  @id "io.modelcontextprotocol/events"
  @list_change_filter "eventsListChanged"
  @subscription_id_key "io.modelcontextprotocol/subscriptionId"

  @doc """
  Builds an entry for `Snodo.Server.Runtime`.

  Each entry in `:events` is a descriptor paired with callbacks. A poll
  callback receives the validated request and `Snodo.Context`. Use
  `poll: {:live, callback}` for polling without replay with leases owned by
  the application. A push source is a `{module, options}` pair implementing
  `Snodo.Extensions.Events.PushSource`.
  The required authorization callback decides access for the requested arguments before
  the source runs. An optional visibility callback filters the catalog.

  `:page_size` and `:max_events` default to 100. `:validator` defaults to
  `Snodo.Schema.Validator.Basic`.

  Set `:list_changed` to true (default false) with a runtime subscription
  source to advertise catalog change notifications. Publish
  `list_changed_event/0` through that source when the visible catalog changes.

  Supply `:webhooks` to enable webhook routes and mark each supported
  event with `webhook: true`. See the package README for the supervised
  source opener and callback approval configuration.
  """
  @spec extension(keyword()) :: {module(), map()}
  def extension(opts) do
    max_events = Keyword.get(opts, :max_events, 100)
    validator = Keyword.get(opts, :validator, Snodo.Schema.Validator.Basic)
    list_changed = Keyword.get(opts, :list_changed, false)

    unless is_integer(max_events) and max_events > 0 do
      raise ArgumentError, "Events max_events must be a positive integer"
    end

    unless is_atom(validator) and Code.ensure_loaded?(validator) and
             function_exported?(validator, :validate, 2) do
      raise ArgumentError, "Events validator must export validate/2"
    end

    unless is_boolean(list_changed) do
      raise ArgumentError, "Events list_changed must be a boolean"
    end

    webhooks = Keyword.get(opts, :webhooks)
    catalog = Catalog.new(Keyword.fetch!(opts, :events), not is_nil(webhooks))

    settings = %{
      catalog: catalog,
      pagination: Pagination.new(page_size: Keyword.get(opts, :page_size, 100)),
      max_events: max_events,
      validator: validator,
      list_changed: list_changed
    }

    case webhooks do
      nil -> {__MODULE__, settings}
      options -> {Routes, Map.put(settings, :webhooks, Routes.configure!(options))}
    end
  end

  @impl true
  def id, do: @id

  @impl true
  def server_settings(%{catalog: _catalog, list_changed: true}), do: %{"listChanged" => true}
  def server_settings(%{catalog: _catalog}), do: %{}

  def server_settings(_options) do
    raise ArgumentError, "Install Events with Snodo.Extensions.Events.extension/1"
  end

  @impl true
  def methods do
    [
      Method.new!(
        protocol_version: @version,
        name: "events/list",
        operation: :list,
        params: :optional,
        client_capability: :optional
      ),
      Method.new!(
        protocol_version: @version,
        name: "events/poll",
        operation: :poll,
        client_capability: :optional
      ),
      Method.new!(
        protocol_version: @version,
        name: "events/stream",
        operation: :push,
        client_capability: :optional
      )
    ]
  end

  @impl true
  def negotiate(_client, server), do: {:ok, server}

  @doc false
  @impl true
  def validate_subscription_settings!(settings, subscription_source?) do
    case Map.get(settings, "listChanged", false) do
      true when not subscription_source? ->
        raise ArgumentError, "Events listChanged requires a configured subscription_source"

      flag when is_boolean(flag) ->
        :ok

      _invalid ->
        raise ArgumentError, "Events listChanged capability must be a boolean"
    end
  end

  @doc "Builds a catalog change event for a runtime subscription source."
  @spec list_changed_event() :: SubscriptionEvent.t()
  def list_changed_event do
    SubscriptionEvent.extension(@id, %{@list_change_filter => true}, :list_changed)
  end

  @doc false
  @impl true
  def subscription_filter(requested, %Context{} = context) do
    case Map.fetch(requested, @list_change_filter) do
      {:ok, true} ->
        case Context.extension_settings(context, @id) do
          %{"listChanged" => true} -> {:ok, %{@list_change_filter => true}}
          _not_enabled -> {:ok, %{}}
        end

      {:ok, invalid} when not is_boolean(invalid) ->
        {:error, Error.invalid_params("subscriptions/listen eventsListChanged must be a boolean")}

      _not_requested ->
        {:ok, %{}}
    end
  end

  @doc false
  @impl true
  def shape_subscription_event(
        %SubscriptionEvent{kind: :extension, payload: :list_changed},
        subscription_id,
        %Context{}
      ) do
    %{
      "jsonrpc" => "2.0",
      "method" => "notifications/events/list_changed",
      "params" => %{"_meta" => %{@subscription_id_key => subscription_id}}
    }
  end

  def shape_subscription_event(%SubscriptionEvent{}, _subscription_id, %Context{}), do: :drop

  @impl true
  def validate_operation(:list, _params, _context), do: :ok
  def validate_operation(:poll, params, _context), do: Poll.validate_request(params)
  def validate_operation(:push, params, _context), do: Push.validate_request(params)

  @impl true
  def dispatch(:list, params, context) do
    %{catalog: catalog, pagination: pagination} = options(context)
    Catalog.list(catalog, params, context, pagination)
  end

  def dispatch(:poll, params, context) do
    %{catalog: catalog, max_events: max_events, validator: validator} = options(context)
    Poll.run(catalog, params, context, max_events, validator)
  end

  def dispatch(:push, params, context) do
    %{catalog: catalog, validator: validator} = options(context)
    Push.run(catalog, params, context, validator)
  end

  @impl true
  def shape_result(_operation, result, _context), do: result.value

  @impl true
  def shape_error(error, _context) do
    shaped = Error.to_json_rpc(error)

    if JSONValue.valid_utf8?(shaped) do
      shaped
    else
      Error.to_json_rpc(Error.internal("Invalid Events error"))
    end
  end

  @impl true
  def transport_policy(%Snodo.Envelope{method: "events/poll", params: %{"name" => name}}, policy)
      when is_binary(name) and byte_size(name) > 0,
      do: Request.named_http_policy(policy, :json)

  # A malformed poll name has no value to mirror. Poll validation reports InvalidParams.
  def transport_policy(%Snodo.Envelope{method: "events/poll"}, policy),
    do: %{policy | stream_mode: :json}

  def transport_policy(%Snodo.Envelope{method: "events/stream"}, policy),
    do: Request.named_http_policy(policy, :sse)

  def transport_policy(_envelope, policy), do: policy

  defp options(%Context{extension_options: options}), do: Map.fetch!(options, @id)
end
