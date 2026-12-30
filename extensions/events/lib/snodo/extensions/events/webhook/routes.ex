defmodule Snodo.Extensions.Events.Webhook.Routes do
  @moduledoc false

  @behaviour Snodo.Extension

  alias Snodo.{Context, Error, Result}
  alias Snodo.Extension.Method
  alias Snodo.Extensions.Events
  alias Snodo.Extensions.Events.{Catalog, Request}
  alias Snodo.Extensions.Events.Webhook.{Admission, RouteOutcome, SubscriptionStore, Worker}

  @version "2026-07-28"
  @open_timeout_ms 5_000
  @route_timeout_ms 10_000
  @lock_retry_ms 25
  @route_methods [
    {"events/subscribe", :webhook_subscribe},
    {"events/unsubscribe", :webhook_unsubscribe}
  ]

  def configure!(opts) when is_list(opts) do
    store = Keyword.fetch!(opts, :store)
    open = Keyword.fetch!(opts, :open)

    unless is_function(open, 3),
      do: raise(ArgumentError, "Events webhook open must have arity three")

    admission = Admission.new!(store, Keyword.put(opts, :authorize, &__MODULE__.authorize/3))
    %{admission: admission, open: open}
  end

  def authorize(name, arguments, context) do
    %{catalog: catalog, validator: validator} = options(context)

    case Request.admit(catalog, name, arguments, context, :webhook, validator) do
      {:ok, _descriptor, true} -> :ok
      {:error, %Error{}} = error -> error
    end
  end

  @impl true
  defdelegate id(), to: Events

  @impl true
  defdelegate server_settings(options), to: Events

  @impl true
  defdelegate negotiate(client, server), to: Events

  @impl true
  defdelegate validate_subscription_settings!(settings, subscription_source?), to: Events

  @impl true
  defdelegate subscription_filter(requested, context), to: Events

  @impl true
  defdelegate shape_subscription_event(event, subscription_id, context), to: Events

  @impl true
  def methods do
    webhook =
      for {name, operation} <- @route_methods do
        Method.new!(
          protocol_version: @version,
          name: name,
          operation: operation,
          client_capability: :optional
        )
      end

    Events.methods() ++ webhook
  end

  @impl true
  def validate_operation(operation, _params, _context)
      when operation in [:webhook_subscribe, :webhook_unsubscribe],
      do: :ok

  def validate_operation(operation, params, context),
    do: Events.validate_operation(operation, params, context)

  @impl true
  def dispatch(:webhook_subscribe, params, context) do
    %{webhooks: webhook} = options(context)

    result =
      Admission.with_subscribe(webhook.admission, params, context, fn store, key, secret, ttl ->
        serialize(store, key.id, fn outcome ->
          subscribe(store, key, secret, ttl, webhook.open, params, context, outcome)
        end)
      end)

    with {:ok, {id, refresh_before, cursor, truncated?, delivery_status}} <- result do
      response = %{
        "resultType" => "complete",
        "id" => id,
        "refreshBefore" => DateTime.to_iso8601(refresh_before),
        "cursor" => cursor,
        "truncated" => truncated? and not is_nil(cursor)
      }

      response =
        if is_nil(delivery_status),
          do: response,
          else: Map.put(response, "deliveryStatus", delivery_status)

      {:ok, Result.structured(response)}
    end
  end

  def dispatch(:webhook_unsubscribe, params, context) do
    %{catalog: catalog, webhooks: webhook} = options(context)

    removed =
      Admission.with_unsubscribe(webhook.admission, params, context, fn store, key ->
        serialize(store, key.id, fn outcome ->
          unsubscribe(store, key, catalog, context, outcome)
        end)
      end)

    with {:ok, worker} <- removed, :ok <- Admission.finish_route_removal(worker) do
      {:ok, Result.structured(%{})}
    end
  end

  def dispatch(operation, params, context), do: Events.dispatch(operation, params, context)

  @impl true
  defdelegate shape_result(operation, result, context), to: Events

  @impl true
  defdelegate shape_error(error, context), to: Events

  @impl true
  def transport_policy(%Snodo.Envelope{method: method}, policy)
      when method in ["events/subscribe", "events/unsubscribe"],
      do: Request.named_http_policy(policy, :json)

  def transport_policy(envelope, policy), do: Events.transport_policy(envelope, policy)

  defp subscribe(store, key, secret, ttl, open, params, context, outcome) do
    with {:ok, worker, record} <-
           Admission.reserve_lease(store, key, secret, ttl, outcome),
         :ok <- active_generation(record) do
      if is_nil(worker),
        do: activate(store, record, open, params, context, outcome),
        else: refresh(store, record, worker, secret, ttl, outcome)
    end
  end

  defp refresh(store, record, worker, secret, ttl, outcome) do
    with {:ok, snapshot} <-
           Admission.store_call(fn -> {:ok, Worker.refresh_snapshot(worker)} end),
         :ok <- active_generation(record),
         {:ok, _result} = success <-
           Admission.refresh_lease(store, record, worker, secret, ttl, outcome, snapshot) do
      success
    else
      {:error, %Error{}} = error -> admission_error(store, record, error, outcome)
    end
  end

  defp unsubscribe(store, key, catalog, context, outcome) do
    with {:ok, record} <- Admission.fetch_lease(store, key),
         :ok <- validate_cleanup_headers(catalog, key, context) do
      Admission.remove_route_lease(store, record, outcome)
    end
  end

  defp activate(store, record, open, params, context, outcome) do
    cursor = Map.get(params, "cursor")
    replay = %{"cursor" => cursor, "maxAgeMs" => Request.max_age(params, cursor)}

    with {:ok, truncated?} <- await_source(open, record, replay, context),
         {:ok, worker} <- Admission.store_call(fn -> SubscriptionStore.worker(store, record) end),
         {:ok, cursor} <- Admission.store_call(fn -> {:ok, Worker.cursor(worker)} end),
         :ok <- active_generation(record),
         {:ok, _result} = success <-
           Admission.store_call(fn ->
             SubscriptionStore.commit_activation(store, record, outcome, cursor, truncated?)
           end) do
      success
    else
      problem -> fail_activation(store, record, problem, outcome)
    end
  end

  defp fail_activation(store, record, problem, outcome) do
    unless SubscriptionStore.retired?(record) do
      timeout = followup_timeout(outcome)
      Admission.store_call(fn -> SubscriptionStore.abort_activation(store, record, timeout) end)
    end

    admission_error(store, record, activation_error(problem), outcome)
  end

  defp active_generation(record) do
    if SubscriptionStore.retired?(record), do: {:error, Catalog.not_found_error()}, else: :ok
  end

  defp await_source(open, record, replay, context) do
    task = Task.async(fn -> open_source(open, record, replay, context) end)

    case Task.yield(task, @open_timeout_ms) || Task.shutdown(task, :brutal_kill) do
      {:ok, result} ->
        result

      nil ->
        {:error, Error.internal("Events webhook source open timed out")}

      {:exit, _reason} ->
        activation_error(:source_failed)
    end
  end

  defp open_source(open, record, replay, context) do
    with :ok <- active_generation(record) do
      case open.(record, replay, context) do
        {:ok, truncated?} = success when is_boolean(truncated?) -> success
        {:error, %Error{}} = error -> error
        _invalid -> activation_error(:invalid_source)
      end
    end
  rescue
    _exception -> activation_error(:source_failed)
  catch
    _kind, _reason -> activation_error(:source_failed)
  end

  defp activation_error({:error, %Error{}} = error), do: error
  defp activation_error({:error, :event_closed}), do: {:error, Catalog.not_found_error()}

  defp activation_error(_problem),
    do: {:error, Error.internal("Could not activate Events webhook source")}

  defp admission_error(
         _store,
         _record,
         {:error, %Error{code: -32_023, data: %{"kind" => "event"}}} = error,
         _outcome
       ),
       do: error

  defp admission_error(store, record, error, outcome) do
    if SubscriptionStore.retired?(record) or event_closed?(store, record.key.name, outcome) or
         SubscriptionStore.retired?(record),
       do: {:error, Catalog.not_found_error()},
       else: error
  end

  defp event_closed?(store, name, outcome) do
    timeout = followup_timeout(outcome)

    Admission.store_call(fn -> SubscriptionStore.event_admission(store, name, timeout) end) ==
      :closed
  end

  # Leave time for the route task to return the original error when the store
  # is slow to answer a cleanup request or an admission lookup.
  defp followup_timeout(outcome) do
    max(div(outcome.deadline - System.monotonic_time(:millisecond), 2), 0)
  end

  defp validate_cleanup_headers(catalog, key, context) do
    case Map.fetch(catalog, key.name) do
      {:ok, event} -> Request.validate_headers(event, key.arguments, context)
      :error -> :ok
    end
  end

  defp serialize(store, id, action) do
    outcome = RouteOutcome.new(@route_timeout_ms)

    try do
      task = Task.async(fn -> with_lock({{__MODULE__, store, id}, self()}, outcome, action) end)

      result =
        case Task.yield(task, @route_timeout_ms) || Task.shutdown(task, :brutal_kill) do
          {:ok, result} -> result
          _unavailable -> route_unavailable(outcome)
        end

      case RouteOutcome.resolve(outcome, result) do
        {:error, :store_unavailable} ->
          {:error, Error.internal("Events webhook subscription store unavailable")}

        resolved ->
          resolved
      end
    after
      RouteOutcome.close(outcome)
    end
  end

  defp route_unavailable(outcome) do
    if RouteOutcome.retired?(outcome),
      do: {:error, Catalog.not_found_error()},
      else: {:error, Error.internal("Events webhook subscription unavailable")}
  end

  defp with_lock(lock, outcome, action) do
    if :global.set_lock(lock, [node()], 0) do
      try do
        action.(outcome)
      after
        :global.del_lock(lock, [node()])
      end
    else
      receive do
      after
        @lock_retry_ms -> with_lock(lock, outcome, action)
      end
    end
  end

  defp options(%Context{extension_options: options}), do: Map.fetch!(options, Events.id())
end
