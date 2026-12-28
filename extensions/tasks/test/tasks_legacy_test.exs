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

  defmodule HideArray do
    @behaviour Snodo.Authorization

    @impl true
    def authorize(_phase, %{name: "array_job"}, _context, _opts),
      do: {:error, Snodo.Error.authorization(-32_003, "Not permitted")}

    def authorize(_phase, _component, _context, _opts), do: :ok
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

    assert legacy.session.server_capabilities["tasks"] == %{}
    refute Map.has_key?(legacy.session.server_capabilities, "extensions")
    assert {:ok, tools} = Client.list_tools(legacy)
    assert Enum.sort(Enum.map(tools, & &1["name"])) == ["array_job", "slow_compute"]
    refute Enum.any?(tools, &Map.has_key?(&1, "execution"))

    assert {:ok, %{"taskId" => id}} = start_job(modern, "working")
    assert_receive {:tasks_barrier_entered, "working", worker}, 2_000

    assert {:error, %Error{code: -32_601}} = legacy_request(legacy, "tasks/cancel", id)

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

  test "an opted-in legacy tool creates a shared task while ordinary calls remain synchronous",
       config do
    url =
      start_server(config, task_tools: ["slow_compute"], legacy_advertisement: %{"cancel" => %{}})

    modern = connect(url, @modern, "owner")
    legacy = connect(url, @legacy, "owner")

    assert %{"tasks" => %{"requests" => %{"tools" => %{"call" => %{}}}}} =
             legacy.session.server_capabilities

    refute Map.has_key?(legacy.session.server_capabilities["tasks"], "cancel")

    assert {:ok, tools} = Client.list_tools(legacy)

    assert %{"execution" => %{"taskSupport" => "optional"}} =
             Enum.find(tools, &(&1["name"] == "slow_compute"))

    refute Map.has_key?(Enum.find(tools, &(&1["name"] == "array_job")), "execution")

    assert {:ok, %{"structuredContent" => %{"label" => "plain"}}} =
             Client.call_tool(legacy, "slow_compute", %{"label" => "plain"})

    assert {:error, %Error{code: -32_601}} =
             Client.request(legacy, "tools/call", %{"name" => "array_job", "task" => %{}})

    assert {:error, %Error{code: -32_602}} =
             Client.request(legacy, "tools/call", %{
               "name" => "slow_compute",
               "task" => %{"ttl" => 0}
             })

    assert {:ok,
            %{
              "task" => %{"taskId" => id, "status" => "working", "ttl" => 6_000}
            } = created} =
             Client.request(legacy, "tools/call", %{
               "name" => "slow_compute",
               "arguments" => %{"label" => "legacy", "block" => true},
               "task" => %{"ttl" => 6_000}
             })

    refute Map.has_key?(created, "resultType")
    assert_receive {:tasks_barrier_entered, "legacy", worker}, 2_000

    assert {:ok, %{"taskId" => ^id, "status" => "working"}} =
             legacy_request(legacy, "tasks/get", id)

    assert {:error, %Error{code: -32_601}} = legacy_request(legacy, "tasks/cancel", id)

    send(worker, {:tasks_release, "legacy"})

    assert {:ok,
            %{
              "structuredContent" => %{"label" => "legacy", "computed" => true},
              "_meta" => %{@related_task => %{"taskId" => ^id}}
            }} = legacy_request(legacy, "tasks/result", id)

    assert {:ok,
            %{
              "taskId" => ^id,
              "status" => "completed",
              "result" => %{
                "resultType" => "complete",
                "structuredContent" => %{"label" => "legacy"}
              }
            }} = Client.request(modern, "tasks/get", %{"taskId" => id}, extension: Tasks)
  end

  test "augmented calls conceal unauthorized tools before validating hints", config do
    url =
      start_server(config,
        task_tools: ["array_job"],
        authorization: {HideArray, refusal: :conceal}
      )

    legacy = connect(url, @legacy, "owner")
    assert {:ok, [%{"name" => "slow_compute"}]} = Client.list_tools(legacy)

    for name <- ["array_job", "missing_job"] do
      assert {:error, %Error{code: -32_602, message: message}} =
               Client.request(legacy, "tools/call", %{"name" => name, "task" => %{"ttl" => 0}})

      assert message == "Unknown tool: #{name}"
    end
  end

  test "a legacy-created array remains structured in storage and reaches legacy as text",
       config do
    url = start_server(config, task_tools: ["array_job"])
    legacy = connect(url, @legacy, "owner")
    modern = connect(url, @modern, "owner")

    assert {:ok, %{"task" => %{"taskId" => id}}} =
             Client.request(legacy, "tools/call", %{"name" => "array_job", "task" => %{}})

    assert {:ok, %{"content" => [%{"type" => "text", "text" => json}]} = result} =
             legacy_request(legacy, "tasks/result", id)

    assert JSON.decode!(json) == ["kept", 7]
    refute Map.has_key?(result, "structuredContent")

    assert {:ok, %{"result" => %{"structuredContent" => ["kept", 7]}}} =
             Client.request(modern, "tasks/get", %{"taskId" => id}, extension: Tasks)
  end

  test "an indefinite default still rejects a finite TTL with no representable expiration",
       config do
    url = start_server(config, task_tools: ["slow_compute"], ttl_ms: nil)
    legacy = connect(url, @legacy, "owner")

    assert {:error,
            %Error{code: -32_602, message: "Task ttl exceeds the supported expiration range"}} =
             Client.request(legacy, "tools/call", %{
               "name" => "slow_compute",
               "arguments" => %{"label" => "invalid TTL", "block" => true},
               "task" => %{"ttl" => 1_000_000_000_000_000}
             })

    refute_received {:tasks_barrier_entered, "invalid TTL", _worker}
  end

  test "the configured TTL must have a representable expiration when there is no hint", config do
    url = start_server(config, task_tools: ["slow_compute"], ttl_ms: 1_000_000_000_000_000)
    legacy = connect(url, @legacy, "owner")

    assert {:error,
            %Error{code: -32_602, message: "Task ttl exceeds the supported expiration range"}} =
             Client.request(legacy, "tools/call", %{
               "name" => "slow_compute",
               "arguments" => %{"label" => "invalid default", "block" => true},
               "task" => %{}
             })

    refute_received {:tasks_barrier_entered, "invalid default", _worker}
  end

  test "legacy cancellation commits once with the caller's scope and stops the worker", config do
    url = start_server(config, cancellation: true, legacy_advertisement: %{})
    modern = connect(url, @modern, "owner")
    legacy = connect(url, @legacy, "owner")
    second = connect(url, @legacy, "owner")
    other = connect(url, @legacy, "other")

    assert legacy.session.server_capabilities["tasks"] == %{"cancel" => %{}}
    assert {:ok, %{"taskId" => id}} = start_job(modern, "stop")
    assert_receive {:tasks_barrier_entered, "stop", worker}, 2_000
    monitor = Process.monitor(worker)

    assert {:error, %Error{code: -32_602, message: "Unknown or inaccessible taskId"}} =
             legacy_request(other, "tasks/cancel", id)

    assert {:ok, %{"status" => "working"}} = legacy_request(legacy, "tasks/get", id)

    responses =
      [legacy, second]
      |> Enum.map(&Task.async(fn -> legacy_request(&1, "tasks/cancel", id) end))
      |> Task.await_many(2_000)

    assert [
             {:ok, %{"taskId" => ^id, "status" => "cancelled", "ttl" => 3_600_000} = snapshot}
           ] = Enum.filter(responses, &match?({:ok, _result}, &1))

    assert [{:error, %Error{code: -32_602, message: "Cannot cancel a terminal task"}}] =
             Enum.filter(responses, &match?({:error, _error}, &1))

    assert {:ok, ^snapshot} = legacy_request(legacy, "tasks/get", id)
    assert_receive {:DOWN, ^monitor, :process, ^worker, _reason}, 2_000

    assert {:ok, %{"status" => "cancelled"}} =
             Client.request(modern, "tasks/get", %{"taskId" => id}, extension: Tasks)

    assert {:ok, %{}} =
             Client.request(modern, "tasks/cancel", %{"taskId" => id}, extension: Tasks)
  end

  test "enabling legacy cancellation requires a runner" do
    assert_raise ArgumentError, "legacy Tasks :cancel requires a :runner", fn ->
      Legacy.server_settings(cancel: true)
    end
  end

  test "legacy cancellation refuses completed tasks and missing IDs", config do
    url = start_server(config, cancellation: true)
    modern = connect(url, @modern, "owner")
    legacy = connect(url, @legacy, "owner")

    assert {:ok, %{"taskId" => id}} = Client.call_tool(modern, "array_job", %{})
    assert {:ok, _result} = legacy_request(legacy, "tasks/result", id)

    assert {:error, %Error{code: -32_602, message: "Cannot cancel a terminal task"}} =
             legacy_request(legacy, "tasks/cancel", id)

    assert {:error, %Error{code: -32_602, message: "Unknown or inaccessible taskId"}} =
             legacy_request(legacy, "tasks/cancel", "missing")

    assert {:ok, %{"status" => "completed"}} = legacy_request(legacy, "tasks/get", id)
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
    legacy =
      config
      |> start_server(sessions: false, cancellation: true)
      |> connect(@legacy, "owner")

    refute Map.has_key?(legacy.session.server_capabilities, "tasks")

    for method <- ["tasks/get", "tasks/cancel"] do
      assert {:error, %Error{code: -32_601}} = legacy_request(legacy, method, "unavailable")
    end
  end

  defp start_server(config, opts \\ []) do
    {task_tools, opts} = Keyword.pop(opts, :task_tools, [])
    {cancellation?, opts} = Keyword.pop(opts, :cancellation, false)
    {legacy_advertisement, opts} = Keyword.pop(opts, :legacy_advertisement)
    {ttl_ms, opts} = Keyword.pop(opts, :ttl_ms, 3_600_000)
    {authorization, opts} = Keyword.pop(opts, :authorization)
    [{Tasks, modern}, {Legacy, legacy}] = config.extensions

    legacy =
      Keyword.merge(legacy,
        runner: if(cancellation? or task_tools != [], do: modern[:runner]),
        cancel: cancellation?,
        owner: modern[:owner],
        task_tools: task_tools,
        ttl_ms: ttl_ms
      )

    runtime_opts = [
      router: config.router,
      protocols: [V2026_07_28, V2025_11_25],
      extensions: [{Tasks, modern}, {Legacy, legacy}],
      authorization: authorization,
      server_info: @server_info
    ]

    runtime_opts =
      if is_map(legacy_advertisement) do
        Keyword.put(runtime_opts, :capabilities, %{
          "tools" => %{},
          "extensions" => %{Tasks.id() => %{}, Legacy.id() => legacy_advertisement}
        })
      else
        runtime_opts
      end

    opts = Keyword.merge([runtime: Runtime.new(runtime_opts), port: 0, sessions: true], opts)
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
