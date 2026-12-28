defmodule Snodo.Extensions.Tasks do
  @moduledoc """
  SEP-2663 Tasks extension for MCP `2026-07-28`.

  Tasks remains outside the core protocol catalog. The extension owns its three
  top-level methods and uses the generic extension middleware seam to augment
  selected `tools/call` operations. Store and runner processes are supplied by
  the application through extension options and are never started implicitly.

  A runtime installs the extension with application policy, for example:

      extensions: [
        {Snodo.Extensions.Tasks,
         store: {Snodo.Extensions.Tasks.Store.Memory, MyApp.TaskStore},
         runner: MyApp.TaskRunner,
         task_support: %{"slow_job" => :optional, "durable_job" => :required}}
      ]

  `:optional` tools execute as tasks when the client declares the extension and
  fall back to ordinary synchronous execution otherwise. `:required` tools
  return `-32021` when the per-request capability is absent. A policy value may
  also be an arity-2 function receiving `(params, context)`, allowing a server
  to decide per invocation.

  Finish ordinary MRTR exchanges before selecting asynchronous execution, or
  use `await_input/3` while a task is running. A worker cannot complete with an
  ordinary input-required result or another task handle; these are failed as
  protocol errors instead of storing a continuation as a terminal result.

  ## Limits

  A task's work input is at most `:max_work_input_bytes` of JSON, default
  262,144 (256 KiB), or `:infinity`; a larger one is refused with -32602 before
  anything is stored. A `taskId` is at most 256 bytes and `subscriptions/listen`
  takes at most 100 `taskIds`; beyond that the request is refused with -32602.

  When the runner is at its `:max_jobs`, or the store at its `:max_tasks` or
  `:max_active_tasks_per_scope`, task creation is refused with a -32603 error
  whose data is `%{"retryable" => true, "limit" => name}`. Nothing is stored,
  and the same call can succeed once running tasks finish or expired tasks are
  reaped.
  """

  @behaviour Snodo.Extension

  alias Snodo.Cancellation
  alias Snodo.Context
  alias Snodo.Envelope
  alias Snodo.Error
  alias Snodo.Extension
  alias Snodo.Extension.Method
  alias Snodo.Extensions.Tasks.Event
  alias Snodo.Extensions.Tasks.ExecutionContext
  alias Snodo.Extensions.Tasks.RetryPolicy
  alias Snodo.Extensions.Tasks.Runner
  alias Snodo.Extensions.Tasks.Snapshot
  alias Snodo.Extensions.Tasks.StatusPublication
  alias Snodo.Extensions.Tasks.Store
  alias Snodo.Extensions.Tasks.Task, as: ProtocolTask
  alias Snodo.Extensions.Tasks.Transition
  alias Snodo.Extensions.Tasks.Work
  alias Snodo.Protocol.V2026_07_28
  alias Snodo.Result
  alias Snodo.Subscription.Event, as: SubscriptionEvent
  alias Snodo.Transport.Policy

  @id "io.modelcontextprotocol/tasks"
  @version "2026-07-28"
  @task_methods ["tasks/get", "tasks/update", "tasks/cancel"]
  @subscription_id_key "io.modelcontextprotocol/subscriptionId"
  @default_max_work_input_bytes 262_144
  @max_task_id_bytes 256
  @max_subscription_task_ids 100
  @capacity_limits [:max_jobs, :max_tasks, :max_active_tasks_per_scope]

  @impl true
  def id, do: @id

  @impl true
  def methods do
    [
      Method.new!(
        protocol_version: @version,
        name: "tasks/get",
        operation: :tasks_get
      ),
      Method.new!(
        protocol_version: @version,
        name: "tasks/update",
        operation: :tasks_update
      ),
      Method.new!(
        protocol_version: @version,
        name: "tasks/cancel",
        operation: :tasks_cancel
      )
    ]
  end

  @impl true
  def negotiate(%{} = client_settings, %{} = server_settings) do
    if map_size(client_settings) == 0 and map_size(server_settings) == 0 do
      {:ok, %{}}
    else
      {:error, Error.invalid_params("The Tasks extension defines no settings")}
    end
  end

  @impl true
  def validate_operation(:tasks_get, params, %Context{}), do: validate_task_id(params)

  def validate_operation(:tasks_cancel, params, %Context{}), do: validate_task_id(params)

  def validate_operation(:tasks_update, params, %Context{}) do
    with :ok <- validate_task_id(params) do
      case Map.fetch(params, "inputResponses") do
        {:ok, responses} when is_map(responses) ->
          validate_input_responses(responses)

        _missing_or_invalid ->
          {:error, Error.invalid_params("tasks/update requires an inputResponses object")}
      end
    end
  end

  @impl true
  def dispatch(:tasks_get, %{"taskId" => task_id}, %Context{} = context) do
    with {:ok, task} <- read_task(context, task_id, @id), do: {:ok, Result.raw(task)}
  end

  def dispatch(
        :tasks_update,
        %{"taskId" => task_id, "inputResponses" => responses},
        %Context{} = context
      ) do
    with {:ok, store} <- fetch_store(context),
         {:ok, access} <- authorize(store, context, {:update, task_id}),
         {:ok, runner} <- fetch_runner(context),
         :ok <- normalize_runner_mutation(Runner.update(runner, task_id, responses, access)) do
      {:ok, Result.raw(%{})}
    end
  end

  def dispatch(:tasks_cancel, %{"taskId" => task_id}, %Context{} = context) do
    with {:ok, runner, access} <- authorize_cancel(context, task_id, @id),
         :ok <- normalize_runner_mutation(Runner.cancel(runner, task_id, access)) do
      {:ok, Result.raw(%{})}
    end
  end

  @doc false
  @spec cancel_task(Context.t(), String.t(), String.t()) ::
          {:ok, Transition.t()} | {:error, Error.t()}
  def cancel_task(%Context{} = context, task_id, extension_id) do
    with {:ok, runner, access} <- authorize_cancel(context, task_id, extension_id) do
      case Runner.cancel_with_transition(runner, task_id, access) do
        {:ok, %Transition{}} = result -> result
        other -> normalize_runner_mutation(other)
      end
    end
  end

  @doc false
  @spec read_task(Context.t(), String.t(), String.t()) ::
          {:ok, ProtocolTask.t()} | {:error, Error.t()}
  def read_task(%Context{} = context, task_id, extension_id) do
    with {:ok, store} <- fetch_store(context, extension_id),
         {:ok, access} <- authorize(store, context, {:get, task_id}),
         {:ok, snapshot} <- fetch_task(store, task_id, access) do
      {:ok, snapshot.task}
    end
  end

  @doc false
  @spec list_tasks(Context.t(), String.t() | nil, pos_integer(), String.t()) ::
          {:ok, [ProtocolTask.t()], String.t() | nil} | {:error, Error.t()}
  def list_tasks(%Context{} = context, cursor, page_size, extension_id) do
    with {:ok, store} <- fetch_store(context, extension_id),
         {:ok, access} <- authorize(store, context, :list) do
      case Store.list_page(store, cursor, page_size, access) do
        {:ok, _tasks, _cursor} = page -> page
        {:error, :invalid_cursor} -> {:error, Error.invalid_params("Invalid task list cursor")}
        {:error, :unauthorized} -> {:error, authorization_error(:list)}
        {:error, reason} -> {:error, Error.internal("Task listing failed", reason)}
      end
    end
  end

  @impl true
  def shape_result(:tasks_get, %Result{kind: :raw, value: %ProtocolTask{} = task}, %Context{}) do
    ProtocolTask.detailed_result(task)
  end

  def shape_result(operation, %Result{}, %Context{})
      when operation in [:tasks_update, :tasks_cancel] do
    %{"resultType" => "complete"}
  end

  def shape_result(_operation, %Result{}, %Context{}), do: %{"resultType" => "complete"}

  @impl true
  def shape_error(%Error{} = error, %Context{}), do: Error.to_json_rpc(error)

  @doc false
  @impl true
  def subscription_filter(requested_filter, %Context{} = context) do
    case Map.fetch(requested_filter, "taskIds") do
      :error ->
        {:ok, %{}}

      {:ok, task_ids} when is_list(task_ids) ->
        contribute_task_ids(task_ids, context)

      {:ok, _invalid} ->
        {:error, Error.invalid_params("subscriptions/listen taskIds must be a list")}
    end
  end

  @doc false
  @impl true
  def shape_subscription_event(
        %SubscriptionEvent{kind: :extension, payload: %ProtocolTask{} = task} = event,
        subscription_id,
        %Context{}
      ) do
    unless task_selected?(event.selector, task.id) do
      raise ArgumentError, "Tasks subscription event selector does not match its payload"
    end

    metadata = Map.put(event.metadata, @subscription_id_key, subscription_id)

    params =
      task
      |> ProtocolTask.notification_params()
      |> Map.put("_meta", metadata)

    %{"jsonrpc" => "2.0", "method" => "notifications/tasks", "params" => params}
  end

  def shape_subscription_event(%SubscriptionEvent{}, _subscription_id, %Context{}) do
    raise ArgumentError, "Tasks subscription events require a protocol Task payload"
  end

  @doc false
  @impl true
  def missing_capability_error(method, %Context{}) when method in @task_methods do
    missing_capability_error()
  end

  @doc false
  @impl true
  def transport_policy(%Envelope{method: method}, %Policy{} = base_policy)
      when method in @task_methods do
    %{
      base_policy
      | required_headers: Enum.uniq(base_policy.required_headers ++ ["mcp-name"]),
        mirrored_headers:
          Map.put(base_policy.mirrored_headers, "mcp-name", %{
            path: ["params", "taskId"],
            encoding: :base64_sentinel
          })
    }
  end

  @doc false
  @impl true
  def around_dispatch({:tools_call, name} = operation, params, %Context{} = context, next)
      when is_binary(name) and is_map(params) and is_function(next, 1) do
    task_context = put_request_params(context, params)

    with {:ok, decision} <- task_decision(name, params, task_context) do
      dispatch_decision(decision, operation, params, task_context, next)
    end
  end

  def around_dispatch(_operation, _params, %Context{} = context, next)
      when is_function(next, 1) do
    next.(context)
  end

  @doc "Returns true when this request negotiated the Tasks extension."
  @spec negotiated?(Context.t()) :: boolean()
  def negotiated?(%Context{} = context), do: Map.has_key?(context.extensions, @id)

  @doc "Builds a protocol-neutral `notifications/tasks` status event for an application source."
  @spec status_event(ProtocolTask.t(), keyword()) :: SubscriptionEvent.t()
  def status_event(%ProtocolTask{} = task, opts \\ []) when is_list(opts) do
    task = ProtocolTask.validate!(task)

    SubscriptionEvent.extension(
      @id,
      %{"taskIds" => [task.id]},
      task,
      metadata: Keyword.get(opts, :metadata, %{})
    )
  end

  @doc "Returns the full request params visible to a task-aware tool."
  @spec request_params(Context.t()) :: map()
  def request_params(%Context{} = context) do
    context
    |> task_options()
    |> Map.get(:request_params, %{})
  end

  @doc "Returns input responses supplied on a pre-task MRTR retry."
  @spec input_responses(Context.t()) :: map()
  def input_responses(%Context{} = context) do
    context
    |> request_params()
    |> Map.get("inputResponses", %{})
  end

  @doc "Returns the stable idempotency key for the current task execution."
  @spec execution_id(Context.t()) :: String.t() | nil
  def execution_id(%Context{} = context) do
    context
    |> task_options()
    |> Map.get(:execution_id)
  end

  @doc """
  Suspends the current Tasks worker until a matching `tasks/update` arrives.

  The key must be unique for the lifetime of the task. The request is exposed
  verbatim in `tasks/get.inputRequests`; callers receive the matching response.
  """
  @spec await_input(Context.t(), String.t(), map()) :: {:ok, map()} | {:error, term()}
  def await_input(%Context{} = context, key, request)
      when is_binary(key) and is_map(request) do
    options = task_options(context)

    with task_id when is_binary(task_id) <- Map.get(options, :task_id),
         runner when not is_nil(runner) <- Map.get(options, :runner),
         {:ok, execution_token} <- Cancellation.normalize(context.cancellation) do
      if context.protocol_version == "2025-11-25",
        do: {:error, :unsupported_protocol},
        else: Runner.await_input(runner, task_id, key, request, execution_token)
    else
      _not_in_task -> {:error, :not_in_task}
    end
  end

  @doc "Generates an unguessable, URL-safe task identifier."
  @spec generate_id() :: String.t()
  def generate_id do
    24
    |> :crypto.strong_rand_bytes()
    |> Base.url_encode64(padding: false)
  end

  defp dispatch_decision(:sync, _operation, _params, context, next), do: next.(context)

  defp dispatch_decision(:optional, operation, params, context, next) do
    if negotiated?(context),
      do: create_task(operation, params, context, next, %{}),
      else: next.(context)
  end

  defp dispatch_decision(:required, operation, params, context, next) do
    if negotiated?(context),
      do: create_task(operation, params, context, next, %{}),
      else: {:error, missing_capability_error()}
  end

  defp dispatch_decision({mode, task_opts}, operation, params, context, next)
       when mode in [:optional, :required] and (is_list(task_opts) or is_map(task_opts)) do
    if negotiated?(context) do
      create_task(operation, params, context, next, normalize_options(task_opts))
    else
      case mode do
        :optional -> next.(context)
        :required -> {:error, missing_capability_error()}
      end
    end
  end

  defp dispatch_decision(other, _operation, _params, _context, _next) do
    {:error, Error.internal("Tasks policy returned an invalid decision", other)}
  end

  defp create_task(operation, params, context, next, task_overrides) do
    overrides = fn -> {:ok, task_overrides} end

    case start_tool_task(operation, params, context, next, @id, overrides) do
      {:ok, %ProtocolTask{} = task} -> {:ok, Result.wire(ProtocolTask.creation_result(task))}
      response -> response
    end
  end

  # Durable work may never reach the router, so check invocation policy and
  # arguments before reading task hints or storing the work.
  @doc false
  @spec start_tool_task(
          term(),
          map(),
          Context.t(),
          Extension.continuation(),
          String.t(),
          (-> {:ok, map()} | {:error, Error.t()})
        ) :: {:ok, ProtocolTask.t() | Result.t()} | {:error, Error.t()}
  def start_tool_task(
        {:tools_call, name} = operation,
        params,
        context,
        next,
        extension_id,
        prepare_overrides
      ) do
    with :ok <- Extension.check_dispatch(operation, params, context),
         {:ok, overrides} <- prepare_overrides.() do
      create_checked_task(name, params, context, next, extension_id, overrides)
    end
  end

  defp create_checked_task(name, params, context, next, extension_id, overrides) do
    options = task_options(context, extension_id)
    {status_target, overrides} = Map.pop(overrides, :status_target)
    work_options = Map.merge(options, overrides)

    with {:ok, store} <- fetch_store(context, extension_id),
         {:ok, runner} <- fetch_runner(context, extension_id),
         {:ok, id} <- generate_task_id(options),
         {:ok, now} <- read_clock(Map.get(options, :clock, &ProtocolTask.timestamp/0)),
         {:ok, task} <- new_task(id, now, options, overrides),
         :ok <- validate_task_expiry(context, task),
         {:ok, work} <- build_work(id, name, params, context, work_options),
         :ok <- check_work_input_size(work, work_options),
         {:ok, access} <- authorize(store, context, {:create, id}),
         fallback = fallback_work({:tools_call, name}, context, next, runner, id, work, options),
         prepare_status = StatusPublication.prepare(status_target, context),
         {:ok, snapshot} <- create_and_start(runner, task, work, access, fallback, prepare_status) do
      {:ok, snapshot.task}
    end
  end

  defp validate_task_expiry(
         %Context{protocol_version: "2025-11-25"},
         %ProtocolTask{created_at: created_at, ttl_ms: ttl}
       )
       when is_integer(ttl) do
    case DateTime.from_iso8601(created_at) do
      {:ok, created, _offset} ->
        if ttl <= DateTime.diff(~U[9999-12-31 23:59:59.999Z], created, :millisecond),
          do: :ok,
          else: {:error, Error.invalid_params("Task ttl exceeds the supported expiration range")}

      _invalid ->
        {:error, Error.internal("Task clock returned an invalid timestamp")}
    end
  end

  defp validate_task_expiry(_context, _task), do: :ok

  defp fallback_work(operation, context, next, runner, id, work, options) do
    task_context =
      context
      |> put_task_runtime(id, work.idempotency_key, runner, options)
      |> ExecutionContext.detach()

    fn %Cancellation{} = cancellation ->
      execute_task(operation, %{task_context | cancellation: cancellation}, next)
    end
  end

  # The runner checks its worker limit, stores the task, and starts it in one
  # call, so a refused task is never stored.
  defp create_and_start(runner, task, work, access, fallback_work, prepare_status) do
    case Runner.create_task(runner, task, work, access, fallback_work, prepare_status) do
      {:ok, %Snapshot{} = snapshot} -> {:ok, snapshot}
      {:error, {:capacity_exceeded, limit}} -> {:error, capacity_error(limit)}
      {:error, reason} -> {:error, Error.internal("Task creation failed", reason)}
    end
  end

  defp execute_task(operation, task_context, next) do
    case next.(task_context) do
      {:ok, %Result{} = result} ->
        shape_task_result(operation, result, task_context)

      {:error, %Error{} = error} ->
        {:failed, Error.to_json_rpc(error), error.message}

      other ->
        error = Error.internal("Task continuation returned an invalid result", other)
        {:failed, Error.to_json_rpc(error), error.message}
    end
  end

  defp shape_task_result(operation, result, context) do
    protocol = task_result_protocol(context)

    with :ok <- validate_task_result(protocol, operation, result, context),
         wire = protocol.shape_result(operation, result, context),
         :ok <- validate_terminal_result(wire) do
      {:completed, wire}
    else
      {:error, %Error{} = error} -> {:failed, Error.to_json_rpc(error), error.message}
    end
  rescue
    exception ->
      error = Error.internal("Task result shaping failed", {exception, __STACKTRACE__})
      {:failed, Error.to_json_rpc(error), error.message}
  end

  defp task_result_protocol(%Context{protocol_version: "2025-11-25"}), do: V2026_07_28
  defp task_result_protocol(%Context{protocol: protocol}), do: protocol

  defp validate_task_result(protocol, operation, result, context) do
    if function_exported?(protocol, :validate_result, 3),
      do: protocol.validate_result(operation, result, context),
      else: :ok
  end

  defp validate_terminal_result(%{"resultType" => type})
       when type in ["input_required", "task"] do
    {:error,
     Error.internal(
       "Task worker returned a continuation; use Tasks.await_input/3 or finish MRTR before creating a task"
     )}
  end

  defp validate_terminal_result(_wire), do: :ok

  defp new_task(id, now, options, overrides) do
    task =
      ProtocolTask.new!(
        id: id,
        created_at: now,
        ttl_ms: Map.get(overrides, :ttl_ms, Map.get(options, :ttl_ms, 3_600_000)),
        poll_interval_ms:
          Map.get(overrides, :poll_interval_ms, Map.get(options, :poll_interval_ms, 250)),
        status_message: Map.get(overrides, :status_message, "Task accepted")
      )

    {:ok, task}
  rescue
    exception -> {:error, Error.internal("Invalid task configuration", exception)}
  end

  defp task_decision(name, params, context) do
    support = task_options(context) |> Map.get(:task_support, %{})
    value = if is_map(support), do: Map.get(support, name, :sync), else: :sync

    decision = if is_function(value, 2), do: value.(params, context), else: value

    {:ok, decision}
  rescue
    exception -> {:error, Error.internal("Tasks policy raised", {exception, __STACKTRACE__})}
  catch
    kind, reason ->
      {:error, Error.internal("Tasks policy terminated", {kind, reason, __STACKTRACE__})}
  end

  defp put_request_params(context, params) do
    update_task_options(context, &Map.put(&1, :request_params, params))
  end

  defp put_task_runtime(context, task_id, execution_id, runner, options) do
    runtime_options =
      options
      |> Map.drop([:store, :task_support, :id_generator, :clock, :work_builder, :retry_policy])
      |> Map.put_new(:request_params, context.request_params)
      |> Map.put(:task_id, task_id)
      |> Map.put(:execution_id, execution_id)
      |> Map.put(:runner, runner)

    put_in(context.extension_options[@id], runtime_options)
  end

  defp update_task_options(%Context{} = context, update) do
    current = task_options(context)
    options = Map.put(context.extension_options, @id, update.(current))
    %{context | extension_options: options}
  end

  defp task_options(%Context{} = context, extension_id \\ @id) do
    context.extension_options
    |> Map.get(extension_id, %{})
    |> normalize_options()
  end

  defp normalize_options(options) when is_list(options), do: Map.new(options)
  defp normalize_options(options) when is_map(options), do: options
  defp normalize_options(_invalid), do: %{}

  defp fetch_store(context, extension_id \\ @id) do
    case Map.fetch(task_options(context, extension_id), :store) do
      {:ok, store} ->
        try do
          {:ok, Store.validate_ref!(store)}
        rescue
          exception -> {:error, Error.internal("Tasks store is misconfigured", exception)}
        end

      :error ->
        {:error, Error.internal("Tasks extension requires a :store option")}
    end
  end

  defp fetch_runner(context, extension_id \\ @id) do
    case Map.fetch(task_options(context, extension_id), :runner) do
      {:ok, runner} -> {:ok, runner}
      :error -> {:error, Error.internal("Tasks extension requires a :runner option")}
    end
  end

  defp authorize_cancel(context, task_id, extension_id) do
    with {:ok, store} <- fetch_store(context, extension_id),
         {:ok, access} <- authorize(store, context, {:cancel, task_id}),
         {:ok, runner} <- fetch_runner(context, extension_id) do
      {:ok, runner, access}
    end
  end

  defp authorize(store, context, action) do
    case Store.authorize(store, context, action) do
      {:ok, access} -> {:ok, access}
      {:error, :unauthorized} -> {:error, authorization_error(action)}
      {:error, reason} -> {:error, Error.internal("Task authorization failed", reason)}
    end
  end

  defp fetch_task(store, task_id, access) do
    case Store.get(store, task_id, access) do
      {:ok, %Snapshot{} = snapshot} -> {:ok, snapshot}
      :not_found -> {:error, unknown_task_error()}
      {:error, reason} -> {:error, Error.internal("Task store lookup failed", reason)}
    end
  end

  defp normalize_runner_mutation(:ok), do: :ok
  defp normalize_runner_mutation(:not_found), do: {:error, unknown_task_error()}

  defp normalize_runner_mutation({:error, reason}),
    do: {:error, Error.internal("Task mutation failed", reason)}

  defp authorization_error({:create, _task_id}),
    do: Error.internal("Task creation was not authorized")

  defp authorization_error(:list), do: Error.invalid_params("Task listing is not accessible")

  defp authorization_error({_action, _task_id}), do: unknown_task_error()

  defp generate_task_id(options) do
    generator = Map.get(options, :id_generator, &generate_id/0)

    case generator.() do
      id when is_binary(id) and id != "" and byte_size(id) <= @max_task_id_bytes ->
        {:ok, id}

      invalid ->
        {:error, Error.internal("Task id generator returned an invalid id", invalid)}
    end
  rescue
    exception -> {:error, Error.internal("Task id generator raised", exception)}
  end

  defp build_work(task_id, name, params, context, options) do
    arguments = Map.get(params, "arguments", %{})

    result =
      case Map.get(options, :work_builder) do
        nil -> Work.tool_call(task_id, name, arguments)
        builder when is_function(builder, 4) -> builder.(task_id, name, arguments, context)
        invalid -> {:error, {:invalid_work_builder, invalid}}
      end

    case normalize_built_work(result, task_id) do
      {:ok, work} -> configure_retry_policy(work, Map.get(options, :retry_policy))
      {:error, _reason} = error -> error
    end
  rescue
    exception ->
      {:error, Error.internal("Task work builder raised", {exception, __STACKTRACE__})}
  catch
    kind, reason ->
      {:error, Error.internal("Task work builder terminated", {kind, reason, __STACKTRACE__})}
  end

  defp check_work_input_size(%Work{input: input}, options) do
    case Map.get(options, :max_work_input_bytes, @default_max_work_input_bytes) do
      :infinity ->
        :ok

      limit when is_integer(limit) and limit > 0 ->
        size = input |> JSON.encode_to_iodata!() |> IO.iodata_length()

        if size <= limit,
          do: :ok,
          else: {:error, Error.invalid_params("Task input is larger than #{limit} bytes")}

      invalid ->
        {:error, Error.internal("Invalid :max_work_input_bytes", invalid)}
    end
  end

  defp normalize_built_work({:ok, %Work{} = work}, task_id), do: validate_work(work, task_id)
  defp normalize_built_work(%Work{} = work, task_id), do: validate_work(work, task_id)

  defp normalize_built_work({:error, reason}, _task_id),
    do: {:error, Error.internal("Task work could not be serialized", reason)}

  defp normalize_built_work(invalid, _task_id),
    do: {:error, Error.internal("Task work builder returned an invalid value", invalid)}

  defp configure_retry_policy(work, nil), do: {:ok, work}

  defp configure_retry_policy(work, %RetryPolicy{} = policy) do
    case Work.put_retry_policy(work, policy) do
      {:ok, configured} -> {:ok, configured}
      {:error, reason} -> {:error, Error.internal("Invalid task retry policy", reason)}
    end
  end

  defp configure_retry_policy(work, delays_ms) when is_list(delays_ms) do
    case RetryPolicy.new(delays_ms) do
      {:ok, policy} -> configure_retry_policy(work, policy)
      {:error, reason} -> {:error, Error.internal("Invalid task retry policy", reason)}
    end
  end

  defp configure_retry_policy(_work, invalid),
    do: {:error, Error.internal("Invalid task retry policy", invalid)}

  defp validate_work(%Work{} = work, task_id) do
    case Work.validate(work) do
      :ok when work.idempotency_key == task_id ->
        {:ok, work}

      :ok ->
        {:error,
         Error.internal(
           "Task work idempotency key must match its task id",
           :idempotency_key_mismatch
         )}

      {:error, reason} ->
        {:error, Error.internal("Task work could not be serialized", reason)}
    end
  end

  defp read_clock(clock) when is_function(clock, 0) do
    case clock.() do
      timestamp when is_binary(timestamp) -> {:ok, timestamp}
      invalid -> {:error, Error.internal("Task clock returned an invalid timestamp", invalid)}
    end
  rescue
    exception -> {:error, Error.internal("Task clock raised", exception)}
  end

  defp read_clock(_invalid),
    do: {:error, Error.internal("Task clock must be an arity-0 function")}

  @doc false
  @spec validate_task_id(map()) :: :ok | {:error, Error.t()}
  def validate_task_id(params) do
    case Map.fetch(params, "taskId") do
      {:ok, task_id} when is_binary(task_id) and task_id != "" ->
        check_task_id_size(task_id)

      _missing_or_invalid ->
        {:error, Error.invalid_params("A non-empty taskId is required")}
    end
  end

  defp check_task_id_size(task_id) when byte_size(task_id) <= @max_task_id_bytes, do: :ok

  defp check_task_id_size(_task_id) do
    {:error, Error.invalid_params("taskId is longer than #{@max_task_id_bytes} bytes")}
  end

  defp validate_input_responses(responses) do
    case Event.input_responses_accepted(responses) do
      {:ok, _event} -> :ok
      {:error, _reason} -> {:error, Error.invalid_params("inputResponses is invalid")}
    end
  end

  defp validate_task_ids(task_ids) when length(task_ids) > @max_subscription_task_ids do
    message = "taskIds must contain at most #{@max_subscription_task_ids} entries"
    {:error, Error.invalid_params(message)}
  end

  defp validate_task_ids(task_ids) do
    cond do
      not Enum.all?(task_ids, &(is_binary(&1) and &1 != "")) ->
        {:error, Error.invalid_params("taskIds must contain non-empty strings")}

      Enum.any?(task_ids, &(byte_size(&1) > @max_task_id_bytes)) ->
        message = "taskIds entries must be at most #{@max_task_id_bytes} bytes"
        {:error, Error.invalid_params(message)}

      true ->
        :ok
    end
  end

  defp contribute_task_ids(task_ids, context) do
    with :ok <- validate_task_ids(task_ids),
         :ok <- require_negotiated_subscription(context),
         {:ok, accepted} <- authorize_task_ids(task_ids, context) do
      if accepted == [], do: {:ok, %{}}, else: {:ok, %{"taskIds" => accepted}}
    end
  end

  defp task_selected?(%{"taskIds" => task_ids}, task_id) when is_list(task_ids) do
    task_id in task_ids
  end

  defp task_selected?(_selector, _task_id), do: false

  defp require_negotiated_subscription(context) do
    if negotiated?(context), do: :ok, else: {:error, missing_capability_error()}
  end

  defp authorize_task_ids(task_ids, context) do
    case fetch_store(context) do
      {:ok, store} -> collect_authorized_task_ids(task_ids, store, context)
      {:error, %Error{} = error} -> {:error, error}
    end
  end

  defp collect_authorized_task_ids(task_ids, store, context) do
    task_ids
    |> Enum.uniq()
    |> Enum.reduce_while({:ok, []}, fn task_id, {:ok, accepted} ->
      case authorized_task?(store, task_id, context) do
        {:ok, true} -> {:cont, {:ok, [task_id | accepted]}}
        {:ok, false} -> {:cont, {:ok, accepted}}
        {:error, %Error{} = error} -> {:halt, {:error, error}}
      end
    end)
    |> reverse_accepted_task_ids()
  end

  defp reverse_accepted_task_ids({:ok, accepted}), do: {:ok, Enum.reverse(accepted)}
  defp reverse_accepted_task_ids({:error, %Error{} = error}), do: {:error, error}

  defp authorized_task?(store, task_id, context) do
    case Store.authorize(store, context, {:get, task_id}) do
      {:ok, access} ->
        case Store.get(store, task_id, access) do
          {:ok, %Snapshot{}} -> {:ok, true}
          :not_found -> {:ok, false}
          {:error, reason} -> {:error, Error.internal("Task store lookup failed", reason)}
        end

      {:error, :unauthorized} ->
        {:ok, false}

      {:error, reason} ->
        {:error, Error.internal("Task authorization failed", reason)}
    end
  end

  defp missing_capability_error do
    %Error{
      code: -32_021,
      message: "Missing required client capability",
      kind: :extension,
      data: %{
        "requiredCapabilities" => %{
          "extensions" => %{@id => %{}}
        }
      }
    }
  end

  defp capacity_error(limit) do
    data =
      if limit in @capacity_limits,
        do: %{"retryable" => true, "limit" => Atom.to_string(limit)},
        else: %{"retryable" => true}

    %Error{
      code: -32_603,
      message: "Task capacity exhausted",
      kind: :execution,
      data: data
    }
  end

  defp unknown_task_error, do: Error.invalid_params("Unknown or inaccessible taskId")
end
