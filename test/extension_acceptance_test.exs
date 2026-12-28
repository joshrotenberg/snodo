defmodule Snodo.ExtensionAcceptanceTest do
  use ExUnit.Case, async: true

  alias Snodo.Client
  alias Snodo.Extension.Method
  alias Snodo.Protocol.V2025_06_18
  alias Snodo.Protocol.V2025_11_25
  alias Snodo.Protocol.V2026_07_28
  alias Snodo.Server
  alias Snodo.Session
  alias Snodo.Session.Exchange
  alias Snodo.Transport.Context, as: TransportContext
  alias Snodo.Transport.Stdio
  alias Snodo.Transport.StreamableHTTP
  alias SnodoTest.ExtensionTestServer
  alias SnodoTest.FutureDialect
  alias SnodoTest.TestCompletions.PackagePrompt
  alias SnodoTest.TestCompletions.RepositoryTemplate
  alias SnodoTest.TestExtensions.AroundInner
  alias SnodoTest.TestExtensions.AroundOuter
  alias SnodoTest.TestExtensions.CoreEmbeddedCollision
  alias SnodoTest.TestExtensions.CoreImplementedCollision
  alias SnodoTest.TestExtensions.CoreUnsupportedCollision
  alias SnodoTest.TestExtensions.CrossCollisionA
  alias SnodoTest.TestExtensions.CrossCollisionB
  alias SnodoTest.TestExtensions.DuplicateId
  alias SnodoTest.TestExtensions.Echo
  alias SnodoTest.TestExtensions.Faulty
  alias SnodoTest.TestExtensions.FaultyAround
  alias SnodoTest.TestExtensions.FutureAround
  alias SnodoTest.TestExtensions.IncompleteSubscriptions
  alias SnodoTest.TestExtensions.LegacyExtension
  alias SnodoTest.TestExtensions.NotNegotiated
  alias SnodoTest.TestExtensions.RequiredCapability
  alias SnodoTest.TestExtensions.UnavailableVersion
  alias SnodoTest.TestFixtures

  defmodule Configured do
    use SnodoTest.TestExtensions.Definition,
      id: "com.example/configured",
      name: "com.example/configured"

    @impl true
    def server_settings(options), do: Access.fetch!(options, :settings)
  end

  defmodule CoreSessionFilter do
    use SnodoTest.TestExtensions.Definition,
      id: "com.example/core-session-filter",
      name: "com.example/core-session-filter",
      version: "2025-11-25"

    @impl true
    def session_subscription_filter(_context),
      do: {:ok, %{"resourceSubscriptions" => ["test://unsubscribed"]}}

    @impl true
    def subscription_filter(_requested, _context), do: {:ok, %{}}

    @impl true
    def shape_subscription_event(_event, _id, _context), do: :drop
  end

  defmodule InitializeSubscriptionSettings do
    use SnodoTest.TestExtensions.Definition,
      id: "com.example/initialize-subscription",
      name: "com.example/initialize-subscription",
      version: "2025-11-25"

    @impl true
    def initialize_capability_name, do: "testSubscription"

    @impl true
    def server_settings(options), do: Keyword.fetch!(options, :settings)

    @impl true
    def validate_subscription_settings!(%{"stream" => true}, false) do
      raise ArgumentError, "testSubscription requires a configured subscription_source"
    end

    def validate_subscription_settings!(_settings, _source_configured?), do: :ok
  end

  test "validates explicit settings and settings projected to initialize for an adapter" do
    with_stream = %{"stream" => true}

    for {explicit, projected} <- [{%{}, with_stream}, {with_stream, %{}}] do
      assert_raise ArgumentError, ~r/testSubscription requires/, fn ->
        TestFixtures.runtime(
          protocols: [V2025_11_25],
          extensions: [{InitializeSubscriptionSettings, settings: projected}],
          capabilities: %{"extensions" => %{InitializeSubscriptionSettings.id() => explicit}}
        )
      end
    end
  end

  test "session extension filters cannot supply core fields even when omitted" do
    runtime =
      TestFixtures.runtime(
        protocols: [V2025_11_25],
        extensions: [CoreSessionFilter]
      )

    context = %Snodo.Context{
      protocol_version: "2025-11-25",
      protocol: V2025_11_25,
      transport: %TransportContext{transport: :session},
      server_capabilities: runtime.capabilities
    }

    assert {:error, %Snodo.Error{message: "Extension requested a core subscription field"}} =
             Snodo.Extension.Registry.session_subscription_filters(
               runtime.extension_registry,
               context
             )
  end

  defmodule OptionalClientCapability do
    @behaviour Snodo.Extension

    alias Snodo.Context
    alias Snodo.Error
    alias Snodo.Result
    alias SnodoTest.TestExtensions.DefaultCallbacks

    @impl true
    def id, do: "com.example/optional-client"

    @impl true
    def methods do
      for {version, name, capability} <- [
            {"2026-07-28", "required", :required},
            {"2026-07-28", "optional", :optional},
            {"2025-11-25", "legacy", :optional}
          ] do
        Method.new!(
          protocol_version: version,
          name: "#{id()}/#{name}",
          operation: :echo,
          client_capability: capability
        )
      end
    end

    @impl true
    def negotiate(%{"enabled" => true}, settings), do: {:ok, settings}
    def negotiate(_client, _server), do: :not_negotiated

    @impl true
    def validate_operation(:echo, %{"value" => value}, _context) when is_binary(value), do: :ok

    def validate_operation(:echo, _params, _context),
      do: {:error, Error.invalid_params("value must be a string")}

    @impl true
    def dispatch(:echo, %{"value" => value}, context) do
      {:ok,
       Result.structured(%{
         "echo" => value,
         "negotiated" => Context.extension_settings(context, id())
       })}
    end

    @impl true
    defdelegate shape_result(operation, result, context), to: DefaultCallbacks

    @impl true
    defdelegate shape_error(error, context), to: DefaultCallbacks
  end

  test "discovery advertises installed modules alongside the derived core capabilities" do
    for options <- [[settings: %{"mode" => "custom"}], %{settings: %{"mode" => "custom"}}] do
      runtime =
        TestFixtures.runtime(
          extensions: [Echo, {Configured, options}],
          prompts: [PackagePrompt],
          resources: [RepositoryTemplate]
        )

      assert {:ok, client} = Client.direct(runtime)
      assert {:ok, %{"capabilities" => capabilities}} = Client.discover(client)

      assert capabilities == %{
               "tools" => %{},
               "prompts" => %{},
               "resources" => %{},
               "completions" => %{},
               "extensions" => %{Echo.id() => %{}, Configured.id() => %{"mode" => "custom"}}
             }
    end
  end

  test "explicit capabilities control module advertisements and settings" do
    capabilities = %{"extensions" => %{Configured.id() => %{"mode" => "explicit"}}}

    runtime = TestFixtures.runtime(extensions: [Echo, Configured], capabilities: capabilities)

    assert runtime.capabilities == capabilities
  end

  test "derived capabilities advertise declared and module extension settings" do
    runtime =
      TestFixtures.runtime(
        extensions: [
          {:declared, "com.example/declared", %{"version" => 1}},
          {Configured, settings: %{"mode" => "custom"}}
        ]
      )

    assert runtime.capabilities["extensions"] == %{
             "com.example/declared" => %{"version" => 1},
             Configured.id() => %{"mode" => "custom"}
           }
  end

  test "discovery and initialize advertise only extensions compatible with their version" do
    runtime =
      TestFixtures.runtime(
        protocols: [V2026_07_28, V2025_11_25],
        extensions: [Echo, LegacyExtension]
      )

    assert {:ok, legacy} = Client.direct(runtime, protocol: "2025-11-25")
    legacy_capabilities = legacy.session.server_capabilities

    assert legacy_capabilities["extensions"] == %{LegacyExtension.id() => %{}}

    assert {:ok, client} = Client.direct(runtime)
    assert {:ok, %{"capabilities" => %{"extensions" => extensions}}} = Client.discover(client)
    assert extensions == %{Echo.id() => %{}}
  end

  test "sessionless stdio and HTTP omit 2025-11-25 extensions" do
    runtime =
      TestFixtures.runtime(
        protocols: [V2025_11_25],
        extensions: [LegacyExtension, Snodo.Apps.extension()]
      )

    raw = %{
      "jsonrpc" => "2.0",
      "id" => 1,
      "method" => "initialize",
      "params" => %{
        "protocolVersion" => "2025-11-25",
        "capabilities" => %{"extensions" => %{LegacyExtension.id() => %{"enabled" => true}}},
        "clientInfo" => %{"name" => "test", "version" => "1"}
      }
    }

    assert %{"result" => %{"capabilities" => stdio_capabilities}} = dispatch_stdio(runtime, raw)
    refute Map.has_key?(stdio_capabilities, "extensions")

    assert %{status: 200, body: body} =
             StreamableHTTP.handle(runtime, %StreamableHTTP.Request{
               method: "POST",
               path: "/mcp",
               headers: [
                 {"content-type", "application/json"},
                 {"accept", "application/json, text/event-stream"}
               ],
               body: JSON.encode!(raw)
             })

    assert %{"result" => %{"capabilities" => http_capabilities}} = JSON.decode!(body)
    refute Map.has_key?(http_capabilities, "extensions")
  end

  test "a 2025-11-25 direct client negotiates through an in-process session snapshot" do
    id = LegacyExtension.id()

    runtime =
      TestFixtures.runtime(
        protocols: [V2025_11_25],
        extensions: [LegacyExtension],
        tools: [SnodoTest.TestTools.ContextEcho]
      )

    offers = %{"extensions" => %{id => %{"enabled" => true}}, "roots" => %{}}

    assert {:ok, client} = Client.direct(runtime, client_capabilities: offers)
    assert client.session.server_capabilities["extensions"] == %{id => %{}}

    assert {:ok, %{"value" => %{^id => %{}}}} =
             Client.request(client, id, %{}, extension: LegacyExtension)

    assert {:ok, %{"structuredContent" => %{"clientCapabilities" => ^offers}}} =
             Client.call_tool(client, "context_echo")
  end

  test "2025-11-25 extension routes use the capabilities stored by initialize" do
    id = LegacyExtension.id()
    advertised = %{id => %{"mode" => "server"}}

    runtime =
      TestFixtures.runtime(
        protocols: [V2025_11_25],
        extensions: [LegacyExtension],
        capabilities: %{"extensions" => advertised}
      )

    for {client_capabilities, expected} <- [
          {%{"extensions" => %{id => %{"enabled" => true}}}, :ok},
          {%{"extensions" => %{id => %{"enabled" => false}}}, :method_not_found},
          {%{}, :method_not_found}
        ] do
      {:ok, session} = start_supervised({Session, runtime: runtime})

      transport = %TransportContext{
        transport: :stdio,
        metadata: %{session: Session.info(session)}
      }

      assert {:ok, %{"result" => %{"capabilities" => %{"extensions" => ^advertised}}}} =
               Exchange.dispatch(
                 runtime,
                 %{
                   "jsonrpc" => "2.0",
                   "id" => 1,
                   "method" => "initialize",
                   "params" => %{
                     "protocolVersion" => "2025-11-25",
                     "capabilities" => client_capabilities,
                     "clientInfo" => %{"name" => "test", "version" => "1"}
                   }
                 },
                 transport
               )

      transport = %{
        transport
        | request_headers: %{"mcp-protocol-version" => "2025-11-25"},
          metadata: %{session: Session.info(session)}
      }

      assert {:ok, nil} =
               Exchange.dispatch(
                 runtime,
                 %{
                   "jsonrpc" => "2.0",
                   "method" => "notifications/initialized"
                 },
                 transport
               )

      assert {:ok, response} =
               Exchange.dispatch(
                 runtime,
                 %{
                   "jsonrpc" => "2.0",
                   "id" => 2,
                   "method" => id,
                   "params" => %{}
                 },
                 transport
               )

      case expected do
        :ok -> assert response["result"] == %{"value" => advertised}
        :method_not_found -> assert method_not_found?(response)
      end

      stop_supervised!(Session)
    end
  end

  test "the client checks extension ownership, version, and both advertisements on 2025-11-25" do
    id = LegacyExtension.id()
    offers = %{"extensions" => %{id => %{"enabled" => true}, Echo.id() => %{}}}

    runtime =
      TestFixtures.runtime(
        protocols: [V2026_07_28, V2025_11_25, V2025_06_18],
        extensions: [LegacyExtension, Echo]
      )

    assert {:ok, client} =
             Client.direct(runtime, protocol: "2025-11-25", client_capabilities: offers)

    assert {:ok, %{"value" => %{^id => %{}}}} =
             Client.request(client, id, %{}, extension: LegacyExtension)

    assert {:error, %Snodo.Error{code: -32_601, kind: :protocol}} =
             Client.request(client, id)

    assert {:error, %Snodo.Error{code: -32_601, kind: :protocol}} =
             Client.request(client, Echo.id(), %{}, extension: Echo)

    assert {:ok, no_offer} = Client.direct(runtime, protocol: "2025-11-25")

    assert {:error, %Snodo.Error{code: -32_601, kind: :protocol}} =
             Client.request(no_offer, id, %{}, extension: LegacyExtension)

    hidden =
      TestFixtures.runtime(
        protocols: [V2025_11_25],
        extensions: [LegacyExtension],
        capabilities: %{}
      )

    assert {:ok, unadvertised} = Client.direct(hidden, client_capabilities: offers)

    assert {:error, %Snodo.Error{code: -32_601, kind: :protocol}} =
             Client.request(unadvertised, id, %{}, extension: LegacyExtension)

    denied_offers = put_in(offers, ["extensions", id, "enabled"], false)

    assert {:ok, denied} =
             Client.direct(runtime, protocol: "2025-11-25", client_capabilities: denied_offers)

    assert {:error, %Snodo.Error{code: -32_601, message: "Method not found: com.example/legacy"}} =
             Client.request(denied, id, %{}, extension: LegacyExtension)

    assert {:ok, older} =
             Client.direct(runtime, protocol: "2025-06-18", client_capabilities: offers)

    refute Map.has_key?(older.session.server_capabilities, "extensions")

    assert {:error, %Snodo.Error{code: -32_601, kind: :protocol}} =
             Client.request(older, id, %{}, extension: LegacyExtension)
  end

  test "a negotiating client can call an automatically advertised route" do
    runtime = TestFixtures.runtime(extensions: [Echo])
    echo_id = Echo.id()

    assert {:ok, client} =
             Client.direct(runtime,
               client_capabilities: %{"extensions" => %{echo_id => %{"mode" => "client"}}}
             )

    assert {:ok,
            %{
              "extensionResult" => %{"value" => "hello"},
              "contextExtensions" => %{^echo_id => %{"clientMode" => "client"}}
            }} = Client.request(client, "com.example/echo", %{"value" => "hello"})
  end

  test "module settings must be a JSON object" do
    for invalid <- [[], %{mode: "atom key"}, %{"mode" => self()}, ~D[2026-11-19]] do
      message =
        "extension #{inspect(Configured)} server_settings/1 must return a JSON object, " <>
          "got: #{inspect(invalid)}"

      assert_raise ArgumentError, message, fn ->
        TestFixtures.runtime(extensions: [{Configured, settings: invalid}])
      end
    end
  end

  @tag mcp_contract: ["extension-registration"]
  test "registration rejects collisions with every part of the exact core catalog" do
    for extension <- [
          CoreImplementedCollision,
          CoreUnsupportedCollision,
          CoreEmbeddedCollision
        ] do
      assert_raise ArgumentError, ~r/collides with the 2026-07-28 core catalog/, fn ->
        TestFixtures.runtime(extensions: [extension])
      end
    end
  end

  test "registration rejects extension-to-extension collisions and duplicate IDs" do
    assert_raise ArgumentError, ~r/is already registered for 2026-07-28/, fn ->
      TestFixtures.runtime(extensions: [CrossCollisionA, CrossCollisionB])
    end

    assert_raise ArgumentError, ~r/duplicate extension id "com.example\/echo"/, fn ->
      TestFixtures.runtime(extensions: [Echo, DuplicateId])
    end
  end

  test "registration rejects an exact version absent from the protocol registry" do
    assert_raise ArgumentError, ~r/targets unavailable protocol 2099-12-31/, fn ->
      TestFixtures.runtime(extensions: [UnavailableVersion])
    end
  end

  test "registration requires subscription filter and event hooks as one lifecycle pair" do
    assert_raise ArgumentError, ~r/must export both subscription_filter\/2/, fn ->
      TestFixtures.runtime(extensions: [IncompleteSubscriptions])
    end
  end

  test "registration accepts keyword and map options and rejects malformed entries" do
    keyword_options = [owner: self(), label: "outer"]
    map_options = %{owner: self(), label: "inner"}

    runtime =
      TestFixtures.runtime(
        extensions: [{AroundOuter, keyword_options}, {AroundInner, map_options}],
        capabilities: middleware_capabilities([AroundOuter, AroundInner])
      )

    assert runtime.extension_registry.options_by_id == %{
             AroundOuter.id() => keyword_options,
             AroundInner.id() => map_options
           }

    assert_raise ArgumentError, ~r/extension options must be a keyword list or map/, fn ->
      TestFixtures.runtime(extensions: [{Echo, [:not_a_keyword]}])
    end

    assert_raise ArgumentError, ~r/extension entries must be modules/, fn ->
      TestFixtures.runtime(extensions: [{"not-a-module", %{}}])
    end
  end

  test "advertised middleware nests in registration order and propagates a derived context" do
    outer_options = [owner: self(), label: "outer"]
    inner_options = %{owner: self(), label: "inner"}

    runtime =
      TestFixtures.runtime(
        extensions: [{AroundOuter, outer_options}, {AroundInner, inner_options}],
        capabilities: middleware_capabilities([AroundOuter, AroundInner])
      )

    response =
      dispatch_direct(
        runtime,
        request("around-unnegotiated", "tools/call", %{
          "name" => "context_echo",
          "arguments" => %{}
        })
      )

    expected_options = %{
      AroundOuter.id() => outer_options,
      AroundInner.id() => inner_options
    }

    assert_receive {:around_dispatch, "outer", :before, false, ^outer_options, ^expected_options,
                    []}

    assert_receive {:around_dispatch, "inner", :before, false, ^inner_options, ^expected_options,
                    ["outer"]}

    assert_receive {:around_dispatch, "inner", :after, false, ^inner_options}
    assert_receive {:around_dispatch, "outer", :after, false, ^outer_options}

    assert get_in(response, [
             "result",
             "structuredContent",
             "metadata",
             "middlewareTrace"
           ]) == ["outer", "inner"]
  end

  test "the same advertised middleware runs after peer negotiation" do
    outer_options = [owner: self(), label: "outer"]

    runtime =
      TestFixtures.runtime(
        extensions: [{AroundOuter, outer_options}],
        capabilities: middleware_capabilities([AroundOuter])
      )

    response =
      dispatch_direct(
        runtime,
        request(
          "around-negotiated",
          "tools/call",
          %{"name" => "context_echo", "arguments" => %{}},
          %{AroundOuter.id() => %{}}
        )
      )

    expected_options = %{AroundOuter.id() => outer_options}

    assert_receive {:around_dispatch, "outer", :before, true, ^outer_options, ^expected_options,
                    []}

    assert_receive {:around_dispatch, "outer", :after, true, ^outer_options}

    assert get_in(response, [
             "result",
             "structuredContent",
             "metadata",
             "middlewareTrace"
           ]) == ["outer"]
  end

  test "installed but unadvertised middleware remains inert" do
    runtime =
      TestFixtures.runtime(
        extensions: [{AroundOuter, owner: self(), label: "not-advertised"}],
        capabilities: %{"tools" => %{}}
      )

    response =
      dispatch_direct(
        runtime,
        request("around-installed-only", "tools/call", %{
          "name" => "context_echo",
          "arguments" => %{}
        })
      )

    refute_receive {:around_dispatch, _label, _stage, _negotiated, _options, _all_options, _trace}

    refute_receive {:around_dispatch, _label, _stage, _negotiated, _options}

    assert get_in(response, [
             "result",
             "structuredContent",
             "metadata",
             "middlewareTrace"
           ]) == nil
  end

  test "middleware and application options are restricted to the selected exact version" do
    current_options = [owner: self(), label: "current"]
    future_options = %{owner: self(), label: "future"}

    runtime =
      TestFixtures.runtime(
        protocols: [V2026_07_28, FutureDialect],
        extensions: [{AroundOuter, current_options}, {FutureAround, future_options}],
        capabilities: middleware_capabilities([AroundOuter, FutureAround])
      )

    raw = %{
      "jsonrpc" => "2.0",
      "id" => "future-around",
      "method" => "acme/echo",
      "params" => %{
        "name" => "echo",
        "arguments" => %{"text" => "future"},
        "_meta" => %{
          "com.acme/protocolVersion" => "2099-01-01",
          "com.acme/clientCapabilities" => %{}
        }
      }
    }

    assert %{"result" => %{"futureValue" => "future"}} = dispatch_direct(runtime, raw)

    expected_options = %{FutureAround.id() => future_options}

    assert_receive {:around_dispatch, "future", :before, false, ^future_options,
                    ^expected_options, []}

    assert_receive {:around_dispatch, "future", :after, false, ^future_options}

    refute_receive {:around_dispatch, "current", _stage, _negotiated, _options, _all_options,
                    _trace}

    refute_receive {:around_dispatch, "current", _stage, _negotiated, _options}
  end

  test "middleware may short-circuit core execution" do
    runtime =
      TestFixtures.runtime(
        extensions: [{FaultyAround, mode: :short_circuit}],
        capabilities: middleware_capabilities([FaultyAround])
      )

    response =
      dispatch_direct(
        runtime,
        request("around-short-circuit", "tools/call", %{
          "name" => "not-registered",
          "arguments" => %{}
        })
      )

    assert get_in(response, ["result", "content"]) == [
             %{"type" => "text", "text" => "short-circuited"}
           ]
  end

  test "raised and invalid middleware results become safe internal errors" do
    for mode <- [:raise, :invalid] do
      runtime =
        TestFixtures.runtime(
          extensions: [{FaultyAround, mode: mode}],
          capabilities: middleware_capabilities([FaultyAround])
        )

      response = dispatch_direct(runtime, request("around-#{mode}", "tools/list"))

      assert get_in(response, ["error", "code"]) == -32_603
      refute inspect(response) =~ "private"
      refute inspect(response) =~ "implementation detail"
    end
  end

  test "an advertised extension can override only its missing-client-capability error" do
    required_id = RequiredCapability.id()

    runtime =
      TestFixtures.runtime(
        extensions: [{RequiredCapability, mode: :required}],
        capabilities: extension_capabilities(RequiredCapability)
      )

    missing =
      dispatch_direct(
        runtime,
        request("required-missing", RequiredCapability.id())
      )

    assert %{
             "error" => %{
               "code" => -32_021,
               "data" => %{
                 "requiredCapabilities" => %{
                   "extensions" => %{^required_id => %{}}
                 }
               }
             }
           } = missing

    negotiated =
      dispatch_direct(
        runtime,
        request(
          "required-present",
          RequiredCapability.id(),
          %{},
          %{RequiredCapability.id() => %{}}
        )
      )

    assert %{"result" => %{"value" => _value}} = negotiated

    installed_only =
      TestFixtures.runtime(extensions: [{RequiredCapability, mode: :raise}], capabilities: %{})

    assert method_not_found?(
             dispatch_direct(
               installed_only,
               request("required-not-advertised", RequiredCapability.id())
             )
           )
  end

  test "missing-capability callback failures are contained without leaking" do
    for mode <- [:raise, :invalid] do
      runtime =
        TestFixtures.runtime(
          extensions: [{RequiredCapability, mode: mode}],
          capabilities: extension_capabilities(RequiredCapability)
        )

      response =
        dispatch_direct(
          runtime,
          request("required-callback-#{mode}", RequiredCapability.id())
        )

      assert get_in(response, ["error", "code"]) == -32_603
      refute inspect(response) =~ "private"
      refute inspect(response) =~ "implementation detail"
    end
  end

  test "installed and advertised are distinct and discovery projects only enabled extensions" do
    assert_raise ArgumentError, ~r/advertises unregistered extension "com.example\/echo"/, fn ->
      TestFixtures.runtime(capabilities: extension_capabilities(Echo))
    end

    installed_only = TestFixtures.runtime(extensions: [Echo], capabilities: %{})

    assert %{"result" => %{"capabilities" => capabilities}} =
             dispatch_direct(installed_only, request("discover-installed", "server/discover"))

    refute Map.has_key?(capabilities, "extensions")

    assert method_not_found?(
             dispatch_direct(
               installed_only,
               request("installed-only", "com.example/echo", %{"value" => "ignored"}, %{
                 Echo.id() => %{"mode" => "client"}
               })
             )
           )

    enabled =
      TestFixtures.runtime(
        extensions: [Echo],
        capabilities: extension_capabilities(Echo, %{"mode" => "server"})
      )

    assert %{
             "result" => %{
               "capabilities" => %{
                 "extensions" => %{"com.example/echo" => %{"mode" => "server"}}
               }
             }
           } = dispatch_direct(enabled, request("discover-enabled", "server/discover"))
  end

  test "both peers must advertise and the extension must accept negotiation" do
    enabled =
      TestFixtures.runtime(
        extensions: [Echo],
        capabilities: extension_capabilities(Echo, %{"mode" => "server"})
      )

    assert dispatch_direct(
             enabled,
             request("client-missing", "com.example/echo", %{"value" => "ignored"})
           )
           |> method_not_found?()

    not_negotiated =
      TestFixtures.runtime(
        extensions: [NotNegotiated],
        capabilities: extension_capabilities(NotNegotiated)
      )

    assert dispatch_direct(
             not_negotiated,
             request(
               "declined",
               "com.example/not-negotiated",
               %{},
               %{NotNegotiated.id() => %{}}
             )
           )
           |> method_not_found?()
  end

  test "an advertised optional route accepts an omitted client declaration and validates the request" do
    runtime = optional_client_runtime()
    method = "#{OptionalClientCapability.id()}/optional"
    raw = request("optional", method, %{"value" => "hello"})
    expected = %{"value" => %{"echo" => "hello", "negotiated" => nil}}

    assert %{"result" => ^expected} = dispatch_direct(runtime, raw)
    assert %{"result" => ^expected} = dispatch_stdio(runtime, raw)

    assert %{status: 200, body: body} =
             StreamableHTTP.handle(runtime, %StreamableHTTP.Request{
               method: "POST",
               path: "/mcp",
               headers: [
                 {"content-type", "application/json"},
                 {"accept", "application/json, text/event-stream"},
                 {"mcp-protocol-version", "2026-07-28"},
                 {"mcp-method", method}
               ],
               body: JSON.encode!(raw)
             })

    assert %{"result" => ^expected} = JSON.decode!(body)

    assert %{"error" => %{"code" => -32_602, "message" => "value must be a string"}} =
             dispatch_direct(runtime, request("invalid", method, %{"value" => 1}))

    assert method_not_found?(
             dispatch_direct(
               runtime,
               request("required", "#{OptionalClientCapability.id()}/required", %{
                 "value" => "hello"
               })
             )
           )
  end

  test "optional routes require server advertisement and honor a client declaration" do
    id = OptionalClientCapability.id()
    method = "#{id}/optional"
    params = %{"value" => "hello"}
    settings = %{"mode" => "server"}

    runtime =
      optional_client_runtime(
        capabilities: extension_capabilities(OptionalClientCapability, settings)
      )

    assert %{"result" => %{"value" => %{"negotiated" => ^settings}}} =
             dispatch_direct(
               runtime,
               request("accept", method, params, %{id => %{"enabled" => true}})
             )

    assert method_not_found?(
             dispatch_direct(runtime, request("declined", method, params, %{id => %{}}))
           )

    hidden = optional_client_runtime(capabilities: %{})
    assert method_not_found?(dispatch_direct(hidden, request("hidden", method, params)))
  end

  test "optional extension routes still require their exact protocol version" do
    id = OptionalClientCapability.id()

    runtime = optional_client_runtime()

    for version <- ["2025-11-25", "2025-06-18"] do
      {:ok, session} = start_supervised({Session, runtime: runtime})

      transport = %TransportContext{
        transport: :stdio,
        metadata: %{session: Session.info(session)}
      }

      initialize = %{
        "jsonrpc" => "2.0",
        "id" => 1,
        "method" => "initialize",
        "params" => %{
          "protocolVersion" => version,
          "capabilities" => %{},
          "clientInfo" => %{"name" => "test", "version" => "1"}
        }
      }

      assert {:ok,
              %{"result" => %{"protocolVersion" => ^version, "capabilities" => capabilities}}} =
               Exchange.dispatch(runtime, initialize, transport)

      transport = %{
        transport
        | request_headers: %{"mcp-protocol-version" => version},
          metadata: %{session: Session.info(session)}
      }

      assert {:ok, nil} =
               Exchange.dispatch(
                 runtime,
                 %{"jsonrpc" => "2.0", "method" => "notifications/initialized"},
                 transport
               )

      raw = %{
        "jsonrpc" => "2.0",
        "id" => 2,
        "method" => "#{id}/optional",
        "params" => %{"value" => "hello"}
      }

      if version == "2025-11-25" do
        assert capabilities["extensions"] == %{id => %{}}

        assert {:ok, %{"result" => %{"value" => %{"echo" => "hello", "negotiated" => nil}}}} =
                 Exchange.dispatch(
                   runtime,
                   %{raw | "id" => 3, "method" => "#{id}/legacy"},
                   transport
                 )
      else
        refute Map.has_key?(capabilities, "extensions")
      end

      assert {:ok, response} = Exchange.dispatch(runtime, raw, transport)
      assert method_not_found?(response)
      stop_supervised!(Session)
    end
  end

  test "an extension method rejects an invalid client capability policy" do
    assert_raise ArgumentError,
                 "extension method client_capability must be :required or :optional",
                 fn ->
                   Method.new!(
                     protocol_version: "2026-07-28",
                     name: "com.example/invalid",
                     operation: :test,
                     client_capability: :unsupported
                   )
                 end
  end

  @tag mcp_contract: ["extension-negotiation-dispatch"]
  test "negotiated settings reach validation, dispatch, and result shaping" do
    runtime = echo_runtime()

    response =
      dispatch_direct(
        runtime,
        request(
          "echo-success",
          "com.example/echo",
          %{"value" => "hello"},
          %{Echo.id() => %{"mode" => "client"}}
        )
      )

    negotiated = %{"clientMode" => "client", "serverMode" => "server"}

    assert response == %{
             "jsonrpc" => "2.0",
             "id" => "echo-success",
             "result" => %{
               "extensionResult" => %{
                 "value" => "hello",
                 "negotiated" => negotiated
               },
               "contextExtensions" => %{Echo.id() => negotiated}
             }
           }
  end

  test "extension validation and dispatch errors use the extension error dialect" do
    runtime = echo_runtime()
    client_extensions = %{Echo.id() => %{"mode" => "client"}}

    invalid =
      dispatch_direct(
        runtime,
        request("invalid", "com.example/echo", %{"value" => 7}, client_extensions)
      )

    assert %{
             "id" => "invalid",
             "error" => %{
               "code" => -32_602,
               "message" => "Echo extension rejected the request",
               "data" => %{
                 "negotiated" => %{"clientMode" => "client", "serverMode" => "server"},
                 "originalData" => %{
                   "extension" => "com.example/echo",
                   "field" => "value"
                 }
               }
             }
           } = invalid

    failed =
      dispatch_direct(
        runtime,
        request(
          "dispatch-error",
          "com.example/echo",
          %{"value" => "dispatch-error"},
          client_extensions
        )
      )

    assert get_in(failed, ["error", "code"]) == -32_603
    assert get_in(failed, ["error", "message"]) == "Echo extension rejected the request"
    refute inspect(failed) =~ "private_dispatch_cause"
  end

  test "raised validation, dispatch, result, and error callbacks never leak implementation details" do
    runtime =
      TestFixtures.runtime(
        extensions: [Faulty],
        capabilities: extension_capabilities(Faulty)
      )

    for stage <- ~w(validate dispatch shape_result shape_error) do
      response =
        dispatch_direct(
          runtime,
          request(
            "fault-#{stage}",
            "com.example/faulty",
            %{"stage" => stage},
            %{Faulty.id() => %{}}
          )
        )

      assert get_in(response, ["error", "code"]) == -32_603
      refute inspect(response) =~ "private"
      refute inspect(response) =~ "implementation detail"
    end
  end

  test "the same negotiated extension has exact direct and stdio behavior" do
    runtime = echo_runtime()

    raw =
      request(
        "transport-parity",
        "com.example/echo",
        %{"value" => "same"},
        %{Echo.id() => %{"mode" => "client"}}
      )

    assert dispatch_direct(runtime, raw) == dispatch_stdio(runtime, raw)
  end

  test "the declarative server DSL installs and advertises an out-of-tree extension" do
    runtime = ExtensionTestServer.runtime()

    response =
      dispatch_direct(
        runtime,
        request(
          "dsl-extension",
          "com.example/echo",
          %{"value" => "from-dsl"},
          %{Echo.id() => %{"mode" => "client"}}
        )
      )

    assert get_in(response, ["result", "extensionResult", "value"]) == "from-dsl"
    assert get_in(response, ["result", "extensionResult", "negotiated", "serverMode"]) == "server"
  end

  defp echo_runtime do
    TestFixtures.runtime(
      extensions: [Echo],
      capabilities: extension_capabilities(Echo, %{"mode" => "server"})
    )
  end

  defp optional_client_runtime(opts \\ []) do
    TestFixtures.runtime(
      [extensions: [OptionalClientCapability], protocols: [V2026_07_28, V2025_11_25, V2025_06_18]] ++
        opts
    )
  end

  defp extension_capabilities(extension, settings \\ %{}) do
    %{
      "tools" => %{},
      "extensions" => %{extension.id() => settings}
    }
  end

  defp middleware_capabilities(extensions) do
    %{
      "tools" => %{},
      "extensions" => Map.new(extensions, &{&1.id(), %{}})
    }
  end

  defp request(id, method, params \\ %{}, client_extensions \\ %{}) do
    client_capabilities =
      if client_extensions == %{},
        do: %{},
        else: %{"extensions" => client_extensions}

    %{
      "jsonrpc" => "2.0",
      "id" => id,
      "method" => method,
      "params" =>
        %{
          "_meta" => V2026_07_28.request_metadata(client_capabilities)
        }
        |> Map.merge(params)
    }
  end

  defp dispatch_direct(runtime, raw) do
    assert {:ok, response} =
             Server.dispatch(runtime, raw, %TransportContext{transport: :direct})

    response
  end

  defp dispatch_stdio(runtime, raw) do
    {:ok, io} = StringIO.open(JSON.encode!(raw) <> "\n")
    assert :ok = Stdio.serve(runtime, input: io, output: io)
    {_input, output} = StringIO.contents(io)
    output |> String.trim() |> JSON.decode!()
  end

  defp method_not_found?(%{"error" => %{"code" => -32_601}}), do: true
  defp method_not_found?(_response), do: false
end
