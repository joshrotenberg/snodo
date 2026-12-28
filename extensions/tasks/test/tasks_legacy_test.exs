defmodule Snodo.Extensions.TasksLegacyTest do
  use ExUnit.Case, async: true

  alias Snodo.Client
  alias Snodo.Error
  alias Snodo.Extensions.Tasks
  alias Snodo.Extensions.Tasks.Legacy
  alias Snodo.Extensions.Tasks.Runner
  alias Snodo.Extensions.Tasks.Store
  alias Snodo.Extensions.Tasks.Store.Memory
  alias Snodo.Extensions.Tasks.Task, as: ProtocolTask
  alias Snodo.Extensions.Tasks.Work
  alias Snodo.Protocol.{V2025_11_25, V2026_07_28}
  alias Snodo.Router
  alias Snodo.Server.Runtime
  alias Snodo.Session
  alias Snodo.Subscription.Hub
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

  defmodule CaptureStatus do
    use Snodo.Tool.Simple, name: "capture_status"
    argument("id", :string, required: true)

    @impl true
    def call(%{"id" => id}, context) do
      owner = Keyword.fetch!(Map.fetch!(context.extension_options, Legacy.id()), :owner)
      send(owner, {:status_event, context, Legacy.status_event(context, id)})
      {:ok, Snodo.Result.text("Checked")}
    end
  end

  defmodule RequirePersistedTask do
    @behaviour Store

    @impl true
    def authorize(store, context, {:get, id} = action) do
      with {:ok, access} <- Memory.authorize(store, context, action),
           {:ok, _snapshot} <- Memory.get(store, id, access) do
        if context.request_method == "tools/call" do
          # Publication authorization must leave no fresh task for a recovery runner to claim.
          :empty = Memory.claim_next(store, "recovery-runner", 30_000)
          authorize_publication(context, id, access)
        else
          {:ok, access}
        end
      else
        :not_found -> {:error, :not_found}
        {:error, _reason} = error -> error
      end
    end

    def authorize(store, context, action), do: Memory.authorize(store, context, action)

    @impl true
    def get(_store, id, {:stall_publication, owner}) do
      send(owner, {:status_publication_started, id, self()})

      receive do
        :release_publication -> :not_found
      end
    end

    def get(store, id, access), do: Memory.get(store, id, access)

    defp authorize_publication(%{client_info: %{"name" => "delayed"}} = context, id, access) do
      send(test_owner(context), {:status_authorization_started, id, self()})

      receive do
        {:allow_status_authorization, ^id} -> {:ok, access}
      end
    end

    defp authorize_publication(
           %{client_info: %{"name" => "stall-publication"}} = context,
           _id,
           _access
         ),
         do: {:ok, {:stall_publication, test_owner(context)}}

    defp authorize_publication(_context, _id, access), do: {:ok, access}

    defp test_owner(context),
      do: Keyword.fetch!(Map.fetch!(context.extension_options, Legacy.id()), :owner)

    for {name, arity} <- Store.behaviour_info(:callbacks), name not in [:authorize, :get] do
      args = Macro.generate_arguments(arity, __MODULE__)
      @impl true
      defdelegate unquote(name)(unquote_splicing(args)), to: Memory
    end
  end

  setup tags do
    owner = self()

    scope = fn context ->
      name = context.client_info["name"]

      if context.request_method == "tasks/result" do
        send(owner, {:result_lookup, name, context.request_id})
      end

      name
    end

    store_module = Map.get(tags, :store_module, Memory)
    store = {store_module, start_supervised!({Memory, scope: scope})}
    runner = start_supervised!({Runner, store: store})

    %{
      store: store,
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

  test "delivers authorized task status to its originating session only", config do
    hub = start_supervised!(Hub)
    router = Router.register_tool(config.router, CaptureStatus)

    config =
      Map.merge(config, %{
        router: router,
        capabilities: %{
          "tools" => %{"listChanged" => true},
          "resources" => %{"subscribe" => true}
        }
      })

    url =
      start_server(config,
        task_tools: ["array_job"],
        status_notifications: true,
        legacy_advertisement: %{},
        subscription_source: {Hub, hub}
      )

    modern = connect(url, @modern, "owner")
    owner = connect(url, @legacy, "owner")
    same_scope = connect(url, @legacy, "owner")
    outsider = connect(url, @legacy, "outsider")

    assert {:ok, %{"taskId" => id}} = Client.call_tool(modern, "array_job", %{})
    assert {:ok, _result} = legacy_request(owner, "tasks/result", id)

    assert {:ok, _result} = Client.call_tool(owner, "capture_status", %{"id" => id})

    assert_receive {:status_event, %{session: %{pid: owner_session}} = owner_context,
                    {:ok, owner_event}}

    inactive =
      update_in(owner_context.server_capabilities["extensions"], &Map.delete(&1, Legacy.id()))

    assert {:error, %Error{code: -32_601}} = Legacy.status_event(inactive, id)
    assert :ok = Session.attach_stream(owner_session, self())

    assert {:ok, _result} = Client.call_tool(same_scope, "capture_status", %{"id" => id})
    assert_receive {:status_event, %{session: %{pid: same_session}}, {:ok, same_event}}
    assert same_session != owner_session
    assert :ok = Session.attach_stream(same_session, self())

    assert {:ok, _result} = Client.call_tool(outsider, "capture_status", %{"id" => id})
    assert_receive {:status_event, _session, {:error, %Error{code: -32_602}}}

    assert {:ok, _report} = Hub.notify_tools_list_changed(hub)

    assert_receive {:mcp_session_message, ^owner_session, core_write,
                    %{"method" => "notifications/tools/list_changed"}}

    assert_receive {:mcp_session_message, ^same_session, same_write,
                    %{"method" => "notifications/tools/list_changed"}}

    send(same_session, {:mcp_session_written, same_write, :ok})
    assert {:ok, %{matched: 1}} = Hub.publish(hub, owner_event)
    assert :ok = Session.subscribe(owner_session, "test://watched", owner_context)
    refute_receive {:mcp_session_message, ^owner_session, _, _}, 25
    send(owner_session, {:mcp_session_written, core_write, :ok})

    assert {:ok, %{matched: 1}} = Hub.publish(hub, same_event)

    for session <- [owner_session, same_session] do
      assert_receive {:mcp_session_message, ^session, acknowledgement,
                      %{
                        "jsonrpc" => "2.0",
                        "method" => "notifications/tasks/status",
                        "params" => %{"taskId" => ^id, "status" => "completed"} = status
                      }}

      refute Map.has_key?(status, "_meta")
      refute Map.has_key?(status, "resultType")
      send(session, {:mcp_session_written, acknowledgement, :ok})
    end
  end

  @tag store_module: RequirePersistedTask
  test "the runner publishes committed completions and cancellations to the creating session",
       config do
    hub = start_supervised!(Hub)
    router = Router.register_tool(config.router, CaptureStatus)

    url =
      start_server(%{config | router: router},
        task_tools: ["slow_compute"],
        cancellation: true,
        status_notifications: true,
        subscription_source: Hub.source(hub)
      )

    owner = connect(url, @legacy, "owner")
    other_session = connect(url, @legacy, "owner")

    for client <- [owner, other_session] do
      assert {:ok, _result} = Client.call_tool(client, "capture_status", %{"id" => "absent"})
    end

    assert_receive {:status_event, %{session: %{pid: owner_pid}}, {:error, %Error{}}}
    assert_receive {:status_event, %{session: %{pid: other_pid}}, {:error, %Error{}}}
    assert :ok = Session.attach_stream(owner_pid, self())
    assert :ok = Session.attach_stream(other_pid, self())

    for terminal <- ["completed", "cancelled"] do
      assert {:ok, %{"task" => %{"taskId" => id, "status" => "working"}}} =
               Client.request(owner, "tools/call", %{
                 "name" => "slow_compute",
                 "arguments" => %{"label" => terminal, "block" => true},
                 "task" => %{}
               })

      assert_receive {:tasks_barrier_entered, ^terminal, worker}, 2_000
      refute_received {:mcp_session_message, ^owner_pid, _, _}

      case terminal do
        "completed" ->
          send(worker, {:tasks_release, terminal})

        "cancelled" ->
          assert {:ok, %{"status" => "cancelled"}} =
                   legacy_request(other_session, "tasks/cancel", id)
      end

      assert_receive {:mcp_session_message, ^owner_pid, ack,
                      %{
                        "method" => "notifications/tasks/status",
                        "params" => %{"taskId" => ^id, "status" => ^terminal}
                      }},
                     2_000

      send(owner_pid, {:mcp_session_written, ack, :ok})
      assert {:ok, %{"status" => ^terminal}} = legacy_request(owner, "tasks/get", id)
      assert {:error, %Error{code: -32_602}} = legacy_request(owner, "tasks/cancel", id)
      refute_receive {:mcp_session_message, ^other_pid, _, _}, 25
      refute_received {:mcp_session_message, ^owner_pid, _, _}
    end
  end

  @tag store_module: RequirePersistedTask
  test "deferred notification authorization never blocks task completion", config do
    hub = start_supervised!(Hub)
    router = Router.register_tool(config.router, CaptureStatus)

    url =
      start_server(%{config | router: router},
        task_tools: ["array_job"],
        status_notifications: true,
        subscription_source: Hub.source(hub)
      )

    owner = connect(url, @legacy, "delayed")
    assert {:ok, _} = Client.call_tool(owner, "capture_status", %{"id" => "absent"})
    assert_receive {:status_event, %{session: %{pid: session}}, {:error, %Error{}}}
    assert :ok = Session.attach_stream(session, self())

    for authorization <- [:allow, :timeout] do
      assert {:ok, %{"task" => %{"taskId" => id}}} =
               Client.request(owner, "tools/call", %{
                 "name" => "array_job",
                 "arguments" => %{},
                 "task" => %{}
               })

      assert_receive {:status_authorization_started, ^id, authorizer}
      assert {:ok, _result} = legacy_request(owner, "tasks/result", id)
      assert {:ok, %{"status" => "completed"}} = legacy_request(owner, "tasks/get", id)
      refute_received {:mcp_session_message, ^session, _, _}

      case authorization do
        :allow ->
          send(authorizer, {:allow_status_authorization, id})

          assert_receive {:mcp_session_message, ^session, acknowledgement,
                          %{"params" => %{"taskId" => ^id, "status" => "completed"}}}

          send(session, {:mcp_session_written, acknowledgement, :ok})

        :timeout ->
          ref = Process.monitor(authorizer)
          assert_receive {:DOWN, ^ref, :process, ^authorizer, :killed}, 2_000
          refute_received {:mcp_session_message, ^session, _, _}
      end
    end
  end

  @tag store_module: RequirePersistedTask
  test "the publisher advances to the next session after a blocked read", config do
    hub = start_supervised!(Hub)
    router = Router.register_tool(config.router, CaptureStatus)

    url =
      start_server(%{config | router: router},
        task_tools: ["array_job"],
        status_notifications: true,
        subscription_source: Hub.source(hub)
      )

    stalled = connect(url, @legacy, "stall-publication")
    owner = connect(url, @legacy, "owner")

    assert {:ok, _} = Client.call_tool(owner, "capture_status", %{"id" => "absent"})
    assert_receive {:status_event, %{session: %{pid: session}}, {:error, %Error{}}}
    assert :ok = Session.attach_stream(session, self())

    call = %{"name" => "array_job", "arguments" => %{}, "task" => %{}}

    assert {:ok, %{"task" => %{"taskId" => stalled_id}}} =
             Client.request(stalled, "tools/call", call)

    assert_receive {:status_publication_started, ^stalled_id, publisher}
    monitor = Process.monitor(publisher)

    assert {:ok, %{"task" => %{"taskId" => id}}} = Client.request(owner, "tools/call", call)

    assert_receive {:DOWN, ^monitor, :process, ^publisher, :killed}, 2_000

    assert_receive {:mcp_session_message, ^session, acknowledgement,
                    %{"params" => %{"taskId" => ^id, "status" => "completed"}}}

    send(session, {:mcp_session_written, acknowledgement, :ok})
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

    assert {:error, %Error{code: -32_601}} =
             Client.request(legacy, "tasks/list", %{}, extension: Legacy)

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

  test "legacy listing paginates tasks from both dialects and excludes other scopes and expired tasks",
       config do
    url = start_server(config, listing: true, list_page_size: 1, task_tools: ["array_job"])
    modern = connect(url, @modern, "owner")
    legacy = connect(url, @legacy, "owner")
    other = connect(url, @legacy, "other")

    assert %{"tasks" => %{"list" => %{}}} = legacy.session.server_capabilities
    assert {:ok, %{"tasks" => []}} = legacy_list(legacy)

    expired = ProtocolTask.new!(id: "expired", created_at: "2025-01-01T00:00:00Z", ttl_ms: 1)

    context = %Snodo.Context{
      client_info: %{"name" => "owner"},
      protocol_version: @legacy,
      protocol: V2025_11_25,
      transport: %Snodo.Transport.Context{transport: :direct}
    }

    assert {:ok, access} = Store.authorize(config.store, context, {:create, expired.id})
    {:ok, work} = Work.tool_call(expired.id, "array_job", %{})
    assert {:ok, _snapshot} = Store.create(config.store, expired, work, access)

    assert {:ok, %{"taskId" => modern_id}} = start_job(modern, "listed")
    assert_receive {:tasks_barrier_entered, "listed", _worker}, 2_000
    assert {:ok, %{"task" => %{"taskId" => legacy_id}}} = start_legacy_array(legacy)
    assert {:ok, %{"task" => %{"taskId" => other_id}}} = start_legacy_array(other)
    assert {:ok, %{"task" => %{"taskId" => _second_other_id}}} = start_legacy_array(other)

    assert {:ok, %{"tasks" => [%{"taskId" => first_id}], "nextCursor" => cursor}} =
             legacy_list(legacy)

    # Changes to task status leave the page boundary valid.
    assert {:ok, %{}} =
             Client.request(modern, "tasks/cancel", %{"taskId" => modern_id}, extension: Tasks)

    assert {:ok, %{"tasks" => [%{"taskId" => second_id}]} = last_page} =
             legacy_list(legacy, %{"cursor" => cursor})

    assert [first_id, second_id] == [modern_id, legacy_id]
    refute Map.has_key?(last_page, "nextCursor")

    assert {:error, %Error{code: -32_602, message: "Invalid task list cursor"}} =
             legacy_list(other, %{"cursor" => cursor})

    assert {:error, %Error{code: -32_602}} = legacy_request(legacy, "tasks/get", other_id)
    assert {:error, %Error{code: -32_602}} = legacy_request(legacy, "tasks/get", expired.id)

    for bad_cursor <- [nil, "", "malformed", String.duplicate("x", 2_049)] do
      assert {:error, %Error{code: -32_602}} = legacy_list(legacy, %{"cursor" => bad_cursor})
    end

    assert {:ok, %{"task" => %{"taskId" => new_id}}} = start_legacy_array(legacy)

    assert {:ok, %{"tasks" => [%{"taskId" => ^second_id}], "nextCursor" => next_cursor}} =
             legacy_list(legacy, %{"cursor" => cursor})

    assert {:ok, %{"tasks" => [%{"taskId" => ^new_id}]}} =
             legacy_list(legacy, %{"cursor" => next_cursor})
  end

  test "legacy listing requires a compatible store and a bounded page size", config do
    assert_raise ArgumentError, "legacy Tasks :list requires a store that supports listing", fn ->
      Legacy.server_settings(list: true, store: {V2025_11_25, :unused})
    end

    assert_raise ArgumentError,
                 "legacy Tasks :list_page_size must be an integer from 1 to 100",
                 fn ->
                   Legacy.server_settings(list: true, store: config.store, list_page_size: 101)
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
    legacy =
      config
      |> start_server(sessions: false, cancellation: true, listing: true)
      |> connect(@legacy, "owner")

    refute Map.has_key?(legacy.session.server_capabilities, "tasks")

    for method <- ["tasks/get", "tasks/cancel"] do
      assert {:error, %Error{code: -32_601}} = legacy_request(legacy, method, "unavailable")
    end

    assert {:error, %Error{code: -32_601}} = legacy_list(legacy)
  end

  defp start_server(config, opts \\ []) do
    {task_tools, opts} = Keyword.pop(opts, :task_tools, [])
    {cancellation?, opts} = Keyword.pop(opts, :cancellation, false)
    {listing?, opts} = Keyword.pop(opts, :listing, false)
    {status_notifications?, opts} = Keyword.pop(opts, :status_notifications, false)
    {subscription_source, opts} = Keyword.pop(opts, :subscription_source)
    {page_size, opts} = Keyword.pop(opts, :list_page_size, 100)
    {legacy_advertisement, opts} = Keyword.pop(opts, :legacy_advertisement)
    {ttl_ms, opts} = Keyword.pop(opts, :ttl_ms, 3_600_000)
    {authorization, opts} = Keyword.pop(opts, :authorization)
    [{Tasks, modern}, {Legacy, legacy}] = config.extensions

    legacy =
      Keyword.merge(legacy,
        runner: if(cancellation? or task_tools != [], do: modern[:runner]),
        cancel: cancellation?,
        list: listing?,
        status_notifications: status_notifications?,
        list_page_size: page_size,
        owner: modern[:owner],
        task_tools: task_tools,
        ttl_ms: ttl_ms
      )

    runtime_opts = [
      router: config.router,
      protocols: [V2026_07_28, V2025_11_25],
      extensions: [{Tasks, modern}, {Legacy, legacy}],
      authorization: authorization,
      subscription_source: subscription_source,
      server_info: @server_info
    ]

    runtime_opts =
      if is_map(legacy_advertisement) do
        capabilities =
          config
          |> Map.get(:capabilities, %{"tools" => %{}})
          |> Map.put("extensions", %{Tasks.id() => %{}, Legacy.id() => legacy_advertisement})

        Keyword.put(runtime_opts, :capabilities, capabilities)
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

  defp legacy_list(client, params \\ %{}),
    do: Client.request(client, "tasks/list", params, extension: Legacy)

  defp start_legacy_array(client),
    do: Client.request(client, "tools/call", %{"name" => "array_job", "task" => %{}})
end
