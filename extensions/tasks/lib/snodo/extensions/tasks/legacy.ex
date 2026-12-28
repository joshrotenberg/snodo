defmodule Snodo.Extensions.Tasks.Legacy do
  @moduledoc """
  Creates, reads, lists, and cancels Tasks over MCP 2025-11-25 sessions.

  Install `{Snodo.Extensions.Tasks.Legacy, store: store_ref}` on a runtime
  that enables `Snodo.Protocol.V2025_11_25`. A mixed-version runtime can use
  the same store reference for this adapter and `Snodo.Extensions.Tasks`.
  Its configured caller scope determines which tasks each client can read.

  Supply `:runner` and `:task_tools` to enable task-augmented calls for a
  list of tool names. Those tools advertise optional task support. A
  `params.task` object can include a positive `ttl` in milliseconds, bounded
  by the adapter's `:ttl_ms` (default 3,600,000 ms). Invalid hints return
  -32602. Use tools that can finish without requesting input during the task.

  Set `cancel: true` (default `false`) with a compatible `:runner` to advertise
  `tasks.cancel` and allow callers authorized by the store to cancel active
  tasks. Attempts to cancel a terminal task return -32602.

  Set `list: true` (default `false`) with a store supporting listing to
  advertise `tasks.list`. Pages contain at most `:list_page_size` tasks,
  which defaults to 100 and accepts 1 through 100. A cursor can be at most
  2,048 bytes. Invalid or expired cursors return -32602.

  Result requests wait for pending work at 100 ms store polling intervals
  within the transport's existing request timeout, which defaults to 30
  seconds and returns -32603 on expiry. Cancelling the request ends the wait.
  """

  @behaviour Snodo.Extension

  alias Snodo.Cancellation
  alias Snodo.Context
  alias Snodo.Error
  alias Snodo.Extension.Method
  alias Snodo.Extensions.Tasks
  alias Snodo.Extensions.Tasks.Store
  alias Snodo.Extensions.Tasks.Task, as: ProtocolTask
  alias Snodo.Extensions.Tasks.Transition
  alias Snodo.Protocol.ToolResult
  alias Snodo.Result
  alias Snodo.Session

  @id "io.modelcontextprotocol/tasks-2025-11-25"
  @version "2025-11-25"
  @related_task "io.modelcontextprotocol/related-task"
  @server_info "io.modelcontextprotocol/serverInfo"
  @poll_ms 100
  @default_ttl_ms 3_600_000
  @max_list_page_size 100
  @max_list_cursor_bytes 2_048

  @impl true
  def id, do: @id

  @impl true
  def initialize_capability_name, do: "tasks"

  @impl true
  def server_settings(options) do
    options = Map.new(options)

    capabilities =
      %{}
      |> maybe_put("cancel", if(cancellation_enabled?(options), do: %{}))
      |> maybe_put("list", if(listing_enabled?(options), do: %{}))

    case task_tools!(options) do
      [] ->
        capabilities

      _tools ->
        if is_nil(options[:runner]) do
          raise ArgumentError, "legacy Tasks :task_tools requires a :runner"
        end

        ttl = Map.get(options, :ttl_ms, @default_ttl_ms)

        unless is_nil(ttl) or (is_integer(ttl) and ttl > 0) do
          raise ArgumentError, "legacy Tasks :ttl_ms must be a positive integer or nil"
        end

        Map.put(capabilities, "requests", %{"tools" => %{"call" => %{}}})
    end
  end

  defp cancellation_enabled?(options) do
    case {Map.get(options, :cancel, false), Map.get(options, :runner)} do
      {true, nil} -> raise ArgumentError, "legacy Tasks :cancel requires a :runner"
      {true, _runner} -> true
      {false, _runner} -> false
      _invalid -> raise ArgumentError, "legacy Tasks :cancel must be a boolean"
    end
  end

  defp listing_enabled?(options) do
    case Map.get(options, :list, false) do
      true -> validate_listing_options!(options)
      false -> false
      _invalid -> raise ArgumentError, "legacy Tasks :list must be a boolean"
    end
  end

  defp validate_listing_options!(options) do
    unless Store.supports_listing?(options[:store]) do
      raise ArgumentError, "legacy Tasks :list requires a store that supports listing"
    end

    unless list_page_size(options) in 1..@max_list_page_size do
      raise ArgumentError, "legacy Tasks :list_page_size must be an integer from 1 to 100"
    end

    true
  end

  defp list_page_size(options), do: Map.get(options, :list_page_size, @max_list_page_size)

  defp task_tools!(options) do
    tools = Map.get(options, :task_tools, [])

    if is_list(tools) and Enum.all?(tools, &(is_binary(&1) and &1 != "")),
      do: tools,
      else: raise(ArgumentError, "legacy Tasks :task_tools must be a list of tool names")
  end

  @impl true
  def initialize_tool_parameter(%{"requests" => %{"tools" => %{"call" => %{}}}}), do: "task"
  def initialize_tool_parameter(_settings), do: nil

  @impl true
  def initialize_tool_fields(name, options) do
    if name in task_tools!(Map.new(options)),
      do: %{"execution" => %{"taskSupport" => "optional"}},
      else: %{}
  end

  @impl true
  def around_dispatch(
        {:tools_call, name} = operation,
        %{"task" => hint} = params,
        %Context{session: %Session{ready?: true}} = context,
        next
      ) do
    options = Map.new(Map.fetch!(context.extension_options, @id))

    overrides = fn ->
      if name in task_tools!(options),
        do: task_options(hint, options),
        else: {:error, Error.method_not_found("tools/call")}
    end

    case Tasks.start_tool_task(operation, params, context, next, @id, overrides) do
      {:ok, %ProtocolTask{} = task} -> {:ok, Result.wire(task)}
      response -> response
    end
  end

  def around_dispatch({:tools_call, _name}, %{"task" => _hint}, _context, _next),
    do: {:error, Error.method_not_found("tools/call")}

  def around_dispatch(_operation, _params, context, next), do: next.(context)

  defp task_options(%{} = hint, options) do
    ttl = Map.get(options, :ttl_ms, @default_ttl_ms)

    case Map.fetch(hint, "ttl") do
      :error ->
        {:ok, %{}}

      {:ok, value} when is_integer(value) and value > 0 ->
        {:ok, %{ttl_ms: min(value, ttl || value)}}

      _invalid ->
        {:error, Error.invalid_params("Task ttl must be a positive integer")}
    end
  end

  defp task_options(_hint, _options), do: {:error, Error.invalid_params("task must be an object")}

  @impl true
  def shape_initialize_tool_result(%Result{kind: :wire, value: %ProtocolTask{} = task}, _context) do
    {:ok, %{"task" => task_status(ProtocolTask.validate!(task))}}
  end

  def shape_initialize_tool_result(_result, _context),
    do: {:error, Error.internal("Invalid legacy task creation result")}

  @impl true
  def methods do
    [
      Method.new!(
        protocol_version: @version,
        name: "tasks/get",
        operation: :get,
        client_capability: :optional
      ),
      Method.new!(
        protocol_version: @version,
        name: "tasks/result",
        operation: :result,
        client_capability: :optional
      ),
      Method.new!(
        protocol_version: @version,
        name: "tasks/cancel",
        operation: :cancel,
        client_capability: :optional
      ),
      Method.new!(
        protocol_version: @version,
        name: "tasks/list",
        operation: :list,
        params: :optional,
        client_capability: :optional
      )
    ]
  end

  @impl true
  def negotiate(_client_settings, _server_settings), do: {:ok, %{}}

  @impl true
  def validate_operation(:cancel, params, %Context{extension_options: extensions}) do
    options = extensions |> Map.get(@id, []) |> Map.new()

    if cancellation_enabled?(options),
      do: Tasks.validate_task_id(params),
      else: {:error, Error.method_not_found("tasks/cancel")}
  end

  def validate_operation(:list, params, %Context{extension_options: extensions}) do
    options = extensions |> Map.get(@id, []) |> Map.new()

    if listing_enabled?(options),
      do: validate_list_cursor(Map.fetch(params, "cursor")),
      else: {:error, Error.method_not_found("tasks/list")}
  end

  def validate_operation(_operation, params, _context), do: Tasks.validate_task_id(params)

  defp validate_list_cursor(:error), do: :ok

  defp validate_list_cursor({:ok, cursor})
       when is_binary(cursor) and byte_size(cursor) in 1..@max_list_cursor_bytes,
       do: :ok

  defp validate_list_cursor(_cursor),
    do: {:error, Error.invalid_params("Invalid task list cursor")}

  @impl true
  def dispatch(:get, %{"taskId" => id}, %Context{} = context) do
    with {:ok, task} <- Tasks.read_task(context, id, @id), do: {:ok, Result.raw(task)}
  end

  def dispatch(:result, %{"taskId" => id}, %Context{} = context) do
    with {:ok, task} <- Tasks.read_task(context, id, @id), do: read_result(task, context)
  end

  def dispatch(:cancel, %{"taskId" => id}, %Context{} = context) do
    case Tasks.cancel_task(context, id, @id) do
      {:ok, %Transition{outcome: :unchanged}} ->
        {:error, Error.invalid_params("Cannot cancel a terminal task")}

      {:ok, %Transition{snapshot: %{task: task}}} ->
        {:ok, Result.raw(task)}

      {:error, %Error{}} = error ->
        error
    end
  end

  def dispatch(:list, params, %Context{} = context) do
    options = Map.new(Map.fetch!(context.extension_options, @id))

    with {:ok, tasks, cursor} <-
           Tasks.list_tasks(context, params["cursor"], list_page_size(options), @id) do
      result = %{"tasks" => Enum.map(tasks, &task_status/1)}
      {:ok, Result.raw(maybe_put(result, "nextCursor", cursor))}
    end
  end

  @impl true
  def shape_result(operation, %Result{value: %ProtocolTask{} = task}, _context)
      when operation in [:get, :cancel],
      do: task_status(task)

  def shape_result(operation, %Result{value: value}, _context) when operation in [:result, :list],
    do: value

  defp task_status(task) do
    %{
      "taskId" => task.id,
      "status" => status(task),
      "createdAt" => task.created_at,
      "lastUpdatedAt" => task.last_updated_at,
      "ttl" => task.ttl_ms
    }
    |> maybe_put("statusMessage", task.status_message)
    |> maybe_put("pollInterval", task.poll_interval_ms)
  end

  @impl true
  def shape_error(%Error{} = error, _context), do: Error.to_json_rpc(error)

  defp status(%ProtocolTask{status: :completed, result: %{"isError" => true}}), do: "failed"
  defp status(%ProtocolTask{status: status}), do: Atom.to_string(status)

  defp read_result(%ProtocolTask{status: :completed, id: id, result: result}, _context) do
    metadata =
      case result["_meta"] do
        value when is_map(value) -> Map.delete(value, @server_info)
        _other -> %{}
      end

    metadata = Map.put(metadata, @related_task, %{"taskId" => id})

    result =
      result
      |> legacy_structured_content()
      |> Map.delete("resultType")
      |> Map.put("_meta", metadata)

    {:ok, Result.raw(result)}
  end

  defp read_result(
         %ProtocolTask{status: :failed, error: %{"code" => code, "message" => message} = error},
         _context
       )
       when is_integer(code) and is_binary(message) do
    {:error,
     %Error{
       code: code,
       message: message,
       data: error["data"],
       kind: :extension
     }}
  end

  defp read_result(%ProtocolTask{status: :failed}, _context),
    do: {:error, Error.internal("The task stored an invalid JSON-RPC error")}

  defp read_result(%ProtocolTask{status: :cancelled}, _context),
    do: {:error, Error.internal("The task was cancelled")}

  defp read_result(%ProtocolTask{id: id}, %Context{} = context) do
    case Cancellation.normalize(context.cancellation) do
      {:ok, token} -> await_result(context, id, token)
      :error -> {:error, Error.internal("Pending task results require transport execution")}
    end
  end

  # The transport owns the deadline and cancels the request's executor
  # worker. A waiter holds no runner lease and starts no background work.
  defp await_result(context, id, token) do
    receive do
    after
      @poll_ms ->
        if Cancellation.cancelled?(token) do
          {:error, Error.internal("The task result request was cancelled")}
        else
          with {:ok, task} <- Tasks.read_task(context, id, @id), do: read_result(task, context)
        end
    end
  end

  defp legacy_structured_content(%{"structuredContent" => value} = result)
       when not is_map(value) do
    [%{"text" => text} = fallback] = ToolResult.structured_content(value)
    content = List.wrap(result["content"])

    already_present? =
      Enum.any?(content, fn
        %{"type" => "text", "text" => ^text} -> true
        _other -> false
      end)

    content = if already_present?, do: content, else: content ++ [fallback]

    result
    |> Map.delete("structuredContent")
    |> Map.put("content", content)
  end

  defp legacy_structured_content(result), do: result

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)
end
