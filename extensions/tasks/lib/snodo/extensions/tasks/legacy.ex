defmodule Snodo.Extensions.Tasks.Legacy do
  @moduledoc """
  Reads existing Tasks over MCP 2025-11-25 sessions.

  Install `{Snodo.Extensions.Tasks.Legacy, store: store_ref}` on a runtime
  that enables `Snodo.Protocol.V2025_11_25`. A mixed-version runtime can use
  the same store reference for this adapter and `Snodo.Extensions.Tasks`.
  Its configured caller scope determines which tasks each client can read.

  The adapter advertises an empty `tasks` capability during session
  initialization and answers `tasks/get` and `tasks/result`. Create tasks
  through the modern extension. Result requests wait for pending work at
  100 ms store polling intervals within the transport's existing request
  timeout, which defaults to 30 seconds and returns -32603 on expiry.
  Cancelling the request ends the wait for that client.
  """

  @behaviour Snodo.Extension

  alias Snodo.Cancellation
  alias Snodo.Context
  alias Snodo.Error
  alias Snodo.Extension.Method
  alias Snodo.Extensions.Tasks
  alias Snodo.Extensions.Tasks.Task, as: ProtocolTask
  alias Snodo.Protocol.ToolResult
  alias Snodo.Result

  @id "io.modelcontextprotocol/tasks-2025-11-25"
  @version "2025-11-25"
  @related_task "io.modelcontextprotocol/related-task"
  @server_info "io.modelcontextprotocol/serverInfo"
  @poll_ms 100

  @impl true
  def id, do: @id

  @impl true
  def initialize_capability_name, do: "tasks"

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
      )
    ]
  end

  @impl true
  def negotiate(_client_settings, _server_settings), do: {:ok, %{}}

  @impl true
  def validate_operation(_operation, params, _context), do: Tasks.validate_task_id(params)

  @impl true
  def dispatch(:get, %{"taskId" => id}, %Context{} = context) do
    with {:ok, task} <- Tasks.read_task(context, id, @id), do: {:ok, Result.raw(task)}
  end

  def dispatch(:result, %{"taskId" => id}, %Context{} = context) do
    with {:ok, task} <- Tasks.read_task(context, id, @id), do: read_result(task, context)
  end

  @impl true
  def shape_result(:get, %Result{value: %ProtocolTask{} = task}, _context) do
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

  def shape_result(:result, %Result{value: value}, _context), do: value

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
