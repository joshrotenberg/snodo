defmodule Snodo.Extensions.TasksLegacyTest do
  use ExUnit.Case, async: true

  alias Snodo.Client
  alias Snodo.Error
  alias Snodo.Extensions.Tasks
  alias Snodo.Extensions.Tasks.Legacy
  alias Snodo.Extensions.Tasks.Runner
  alias Snodo.Extensions.Tasks.Store.Memory
  alias Snodo.Protocol.{V2025_11_25, V2026_07_28}
  alias Snodo.Router
  alias Snodo.Server.Runtime
  alias Snodo.Transport.StreamableHTTP.Server
  alias SnodoTest.TasksTestTools.SlowCompute

  @legacy "2025-11-25"
  @modern "2026-07-28"
  @related_task "io.modelcontextprotocol/related-task"
  @server_info %{"name" => "legacy-tasks-test", "version" => "1"}

  defmodule ArrayJob do
    use Snodo.Tool, name: "array_job"

    @impl true
    def call(%{"raw" => true}, _context) do
      {:ok, Snodo.Result.raw(%{"structuredContent" => ["kept", 7], "content" => []})}
    end

    def call(_arguments, _context), do: {:ok, Snodo.Result.structured(["kept", 7])}
  end

  setup do
    owner = self()

    scope = fn context ->
      name = context.client_info["name"]

      if context.request_method == "tasks/result" do
        send(owner, {:result_lookup, name, context.request_id})
      end

      name
    end

    store = {Memory, start_supervised!({Memory, scope: scope})}
    runner = start_supervised!({Runner, store: store})

    %{
      router: Router.new() |> Router.register_tool(SlowCompute) |> Router.register_tool(ArrayJob),
      extensions: [
        {Tasks,
         store: store,
         runner: runner,
         owner: owner,
         task_support: %{"slow_compute" => :optional, "array_job" => :optional}},
        {Legacy, store: store}
      ]
    }
  end

  test "a standard-only legacy client reads a modern task and its deferred result", config do
    url = start_server(config)
    modern = connect(url, @modern, "owner")
    legacy = connect(url, @legacy, "owner")
    other = connect(url, @legacy, "other")

    assert %{"tasks" => %{}} = legacy.session.server_capabilities
    refute Map.has_key?(legacy.session.server_capabilities, "extensions")
    assert {:ok, tools} = Client.list_tools(legacy)
    assert Enum.sort(Enum.map(tools, & &1["name"])) == ["array_job", "slow_compute"]
    refute Enum.any?(tools, &Map.has_key?(&1, "execution"))

    assert {:ok, %{"taskId" => id}} = start_job(modern, "working")
    assert_receive {:tasks_barrier_entered, "working", worker}, 2_000

    assert {:ok, %{"taskId" => ^id, "status" => "working", "ttl" => 3_600_000} = status} =
             legacy_request(legacy, "tasks/get", id)

    refute Map.has_key?(status, "resultType")

    for method <- ["tasks/get", "tasks/result"] do
      assert {:error, %Error{code: -32_602, message: "Unknown or inaccessible taskId"}} =
               legacy_request(other, method, id)
    end

    assert_receive {:result_lookup, "other", _request_id}

    waiter = Task.async(fn -> legacy_request(legacy, "tasks/result", id) end)
    assert_receive {:result_lookup, "owner", _request_id}
    assert Task.yield(waiter, 0) == nil

    send(worker, {:tasks_release, "working"})

    assert {:ok,
            %{
              "content" => [%{"type" => "text", "text" => _}],
              "structuredContent" => %{"label" => "working", "computed" => true},
              "isError" => false,
              "_meta" => %{@related_task => %{"taskId" => ^id}}
            } = result} = Task.await(waiter, 2_000)

    assert Map.keys(result) |> Enum.sort() == ~w(_meta content isError structuredContent)
    assert {:ok, %{"status" => "completed"}} = legacy_request(legacy, "tasks/get", id)

    assert {:ok, %{"result" => %{"resultType" => "complete", "structuredContent" => output}}} =
             Client.request(modern, "tasks/get", %{"taskId" => id}, extension: Tasks)

    assert output == result["structuredContent"]
  end

  test "non-object modern structured output reaches legacy clients as text", config do
    url = start_server(config)
    modern = connect(url, @modern, "owner")
    legacy = connect(url, @legacy, "owner")

    for arguments <- [%{}, %{"raw" => true}] do
      assert {:ok, %{"taskId" => id}} = Client.call_tool(modern, "array_job", arguments)

      assert {:ok, %{"content" => [%{"type" => "text", "text" => text}]} = result} =
               legacy_request(legacy, "tasks/result", id)

      assert JSON.decode!(text) == ["kept", 7]
      refute Map.has_key?(result, "structuredContent")

      assert {:ok, %{"result" => %{"structuredContent" => ["kept", 7]}}} =
               Client.request(modern, "tasks/get", %{"taskId" => id}, extension: Tasks)
    end
  end

  test "the result request deadline leaves the underlying task running", config do
    url = start_server(config, request_timeout: 500)
    modern = connect(url, @modern, "owner")
    legacy = connect(url, @legacy, "owner")

    assert {:ok, %{"taskId" => id}} = start_job(modern, "timeout")
    assert_receive {:tasks_barrier_entered, "timeout", worker}, 2_000

    assert {:error, %Error{code: -32_603, message: "Request execution timed out"}} =
             legacy_request(legacy, "tasks/result", id)

    assert Process.alive?(worker)
    assert {:ok, %{"status" => "working"}} = legacy_request(legacy, "tasks/get", id)
    send(worker, {:tasks_release, "timeout"})

    assert {:ok, %{"structuredContent" => %{"label" => "timeout"}}} =
             legacy_request(legacy, "tasks/result", id)
  end

  test "a session cancel frees the only executor slot without cancelling the task", config do
    url = start_server(config, max_concurrency: 1, request_timeout: 5_000)
    modern = connect(url, @modern, "owner")
    legacy = connect(url, @legacy, "owner")

    assert {:ok, %{"taskId" => id}} = start_job(modern, "cancel")
    assert_receive {:tasks_barrier_entered, "cancel", worker}, 2_000

    waiter = Task.async(fn -> legacy_request(legacy, "tasks/result", id) end)
    assert_receive {:result_lookup, "owner", request_id}

    cancellation =
      Task.async(fn ->
        Client.notify(legacy, "notifications/cancelled", %{"requestId" => request_id})
      end)

    assert {:ok, :ok} = Task.yield(cancellation, 1_000)
    assert {:ok, {:error, %Error{kind: :transport}}} = Task.yield(waiter, 1_000)
    assert Process.alive?(worker)
    assert {:ok, %{"status" => "working"}} = legacy_request(legacy, "tasks/get", id)

    send(worker, {:tasks_release, "cancel"})
  end

  test "a sessionless client receives no Tasks capability", config do
    legacy = config |> start_server(sessions: false) |> connect(@legacy, "owner")

    refute Map.has_key?(legacy.session.server_capabilities, "tasks")

    assert {:error, %Error{code: -32_601}} =
             legacy_request(legacy, "tasks/get", "unavailable")
  end

  defp start_server(config, opts \\ []) do
    runtime =
      Runtime.new(
        router: config.router,
        protocols: [V2026_07_28, V2025_11_25],
        extensions: config.extensions,
        server_info: @server_info
      )

    opts = Keyword.merge([runtime: runtime, port: 0, sessions: true], opts)
    server = start_supervised!({Server, opts})
    Server.url(server)
  end

  defp connect(url, protocol, name) do
    info = %{"name" => name, "version" => "1"}
    opts = [protocol: protocol, client_info: info, timeout: 3_000]

    opts =
      if protocol == @modern,
        do: Keyword.put(opts, :client_capabilities, %{"extensions" => %{Tasks.id() => %{}}}),
        else: opts

    assert {:ok, client} = Client.connect({:http, url}, opts)
    on_exit(fn -> Client.close(client) end)
    client
  end

  defp start_job(client, label),
    do: Client.call_tool(client, "slow_compute", %{"label" => label, "block" => true})

  defp legacy_request(client, method, id),
    do: Client.request(client, method, %{"taskId" => id}, extension: Legacy)
end
