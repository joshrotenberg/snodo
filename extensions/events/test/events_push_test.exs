defmodule Snodo.Extensions.EventsPushTest do
  use ExUnit.Case, async: true

  alias Snodo.Client
  alias Snodo.Client.Subscription, as: ClientSubscription
  alias Snodo.Error
  alias Snodo.Extensions.Events
  alias Snodo.Extensions.Events.Client, as: EventsClient
  alias Snodo.Protocol.V2026_07_28
  alias Snodo.Server.Executor
  alias Snodo.Subscription
  alias Snodo.Test, as: MCPTest
  alias Snodo.Transport.StreamableHTTP

  @subscription_id "io.modelcontextprotocol/subscriptionId"
  @descriptor %{
    "name" => "counter.changed",
    "inputSchema" => %{
      "type" => "object",
      "properties" => %{"region" => %{"type" => "string", "x-mcp-header" => "Region"}}
    },
    "payloadSchema" => %{
      "type" => "object",
      "required" => ["count"],
      "properties" => %{"count" => %{"type" => "integer"}}
    }
  }

  defmodule Source do
    @behaviour Events.PushSource

    @impl true
    def open(request, context, opts) do
      send(opts.owner, {:opened, request, context.request_method})

      if opts.wait_open? do
        send(opts.owner, {:opening, self()})

        receive do
          :return_handle -> :ok
        end
      end

      {:ok, opts.position, context.request_id}
    end

    @impl true
    def next(id, opts) do
      send(opts.owner, {:pull, id, self()})

      receive do
        {:deliver, item} -> item
      end
    end

    @impl true
    def close(id, reason, opts) do
      if opts.wait_close? do
        send(opts.owner, {:closing, self()})

        receive do
          :finish_close -> :ok
        end
      end

      send(opts.owner, {:closed, id, reason})
      :ok
    end
  end

  defmodule OwnedSource do
    @behaviour Events.PushSource

    @impl true
    def open(_request, _context, _options) do
      table = :ets.new(:events_open_handle, [:set])

      :ets.insert(
        table,
        {:event,
         %{
           "eventId" => "owned",
           "timestamp" => "2026-12-26T20:00:00Z",
           "data" => %{"count" => 1}
         }}
      )

      {:ok, %{}, table}
    end

    @impl true
    def next(table, _options), do: {:event, :ets.lookup_element(table, :event, 2)}

    @impl true
    def close(table, _reason, owner) do
      send(owner, {:table_owner, :ets.info(table, :owner)})
    end
  end

  defmodule BlockingValidator do
    alias Snodo.Schema.Validator.Basic

    def validate(%{"count" => _} = value, schema) do
      send(Process.whereis(__MODULE__), {:validating, self()})

      receive do
        :validate -> Basic.validate(value, schema)
      end
    end

    def validate(value, schema), do: Basic.validate(value, schema)
  end

  test "cancellation releases the quota during acquisition and closes a late source handle" do
    executor = start_supervised!(Executor)
    slot = {executor, :test_subscriptions, 1}
    runtime = runtime(wait_open?: true, wait_close?: true)
    params = %{"name" => @descriptor["name"]}

    opener =
      spawn(fn -> dispatch(runtime, "events/stream", params, %{subscription_slot: slot}) end)

    opener_monitor = Process.monitor(opener)
    assert_receive {:opening, acquisition}
    assert {:links, [relay]} = Process.info(acquisition, :links)
    :erlang.trace(relay, true, [:receive])

    assert {:error, :exhausted} = Executor.reserve_slot(executor, :test_subscriptions, 1, self())
    Process.exit(opener, :kill)
    assert_receive {:DOWN, ^opener_monitor, :process, ^opener, :killed}
    assert_receive {:trace, ^relay, :receive, {:DOWN, _, :process, ^opener, :killed}}
    :erlang.trace(relay, false, [:receive])

    # The relay finishes handling the opener's exit before answering this call.
    :sys.get_state(relay)
    assert {:ok, reservation} = Executor.reserve_slot(executor, :test_subscriptions, 1, self())
    assert :ok = Executor.release_reservation(reservation)

    send(acquisition, :return_handle)
    assert_receive {:closing, ^relay}
    opening_pool = {:test_subscriptions, :push_open}
    assert {:ok, waiting} = Executor.reserve_slot(executor, opening_pool, 2, self())
    assert {:error, :exhausted} = Executor.reserve_slot(executor, opening_pool, 2, self())
    :ok = Executor.release_reservation(waiting)
    send(relay, :finish_close)
    assert_receive {:closed, "events-request", {:disconnected, {:opener_down, :killed}}}
    refute_received {:closed, _, _}
  end

  test "the opening process retains a process-owned handle until source cleanup" do
    runtime = runtime(source: {OwnedSource, self()})

    assert {:stream, stream} =
             dispatch(runtime, "events/stream", %{"name" => @descriptor["name"]})

    {worker, monitor} = Subscription.start_notification_worker(stream, self())
    :ok = Subscription.continue(worker)

    assert_receive {:mcp_subscription, ^worker, {:ok, %{"params" => %{"eventId" => "owned"}}}}

    :ok = Subscription.close(stream, :complete)
    :ok = Subscription.stop_worker(worker, monitor)
    assert_receive {:table_owner, owner}
    assert is_pid(owner)
    refute Process.alive?(owner)
  end

  test "a blocked payload validator leaves heartbeats and cancellation responsive" do
    Process.register(self(), BlockingValidator)
    runtime = runtime(validator: BlockingValidator)

    assert {:stream, stream} =
             dispatch(runtime, "events/stream", %{
               "name" => @descriptor["name"],
               "heartbeatMs" => 1_000
             })

    {worker, monitor} = Subscription.start_notification_worker(stream, self())
    send(pull(worker), {:deliver, {:event, occurrence(nil)}})
    assert_receive {:validating, validator}
    validator_monitor = Process.monitor(validator)

    assert_receive {:mcp_subscription, ^worker,
                    {:ok, %{"method" => "notifications/events/heartbeat"}}},
                   2_000

    :ok = Subscription.close(stream, {:cancelled, nil})
    :ok = Subscription.stop_worker(worker, monitor)
    assert_receive {:closed, "events-request", {:cancelled, nil}}
    assert_receive {:DOWN, ^validator_monitor, :process, ^validator, :killed}
  end

  test "push checks the subscription quota before calling the source" do
    executor = start_supervised!(Executor)
    metadata = %{subscription_slot: {executor, :test_subscriptions, 1}}
    runtime = runtime()
    params = %{"name" => @descriptor["name"]}

    assert {:stream, stream} = dispatch(runtime, "events/stream", params, metadata)
    assert_receive {:opened, _, _}
    assert {^executor, _reference} = stream.slot_reservation

    assert {:ok,
            %{
              "error" => %{
                "code" => -32_025,
                "data" => %{"limit" => "subscriptions", "max" => 1}
              }
            }} = dispatch(runtime, "events/stream", params, metadata)

    refute_received {:opened, _, _}
    :ok = Subscription.close(stream, :complete)
    assert_receive {:closed, "events-request", :complete}

    assert {:stream, replacement} = dispatch(runtime, "events/stream", params, metadata)
    assert_receive {:opened, _, _}
    :ok = Subscription.close(replacement, :complete)
    assert_receive {:closed, "events-request", :complete}
  end

  test "push uses the saved cursor, grants heartbeats, and keeps one pull pending during a heartbeat" do
    runtime = runtime(position: %{"cursor" => "replayed", "truncated" => true})

    assert {:stream, stream} =
             dispatch(runtime, "events/stream", %{
               "name" => @descriptor["name"],
               "arguments" => %{"region" => "west"},
               "cursor" => "saved",
               "maxAgeMs" => 9_000.0,
               "heartbeatMs" => 10
             })

    assert_receive {:opened,
                    %{
                      "name" => "counter.changed",
                      "arguments" => %{"region" => "west"},
                      "cursor" => "saved",
                      "maxAgeMs" => 9_000,
                      "heartbeatMs" => 1_000
                    }, "events/stream"}

    assert {:ok,
            %{
              "method" => "notifications/events/active",
              "params" => %{
                "cursor" => "replayed",
                "truncated" => true,
                "heartbeatMs" => 1_000,
                "_meta" => %{@subscription_id => "events-request"}
              }
            }} = Subscription.acknowledgement(stream)

    {worker, monitor} = Subscription.start_notification_worker(stream, self())

    first = pull(worker)
    send(first, {:deliver, {:event, occurrence("after")}})

    assert_receive {:mcp_subscription, ^worker,
                    {:ok,
                     %{
                       "method" => "notifications/events/event",
                       "params" => %{
                         "eventId" => "event-1",
                         "name" => "counter.changed",
                         "cursor" => "after",
                         "_meta" => %{@subscription_id => "events-request"}
                       }
                     }}}

    waiting = pull(worker)

    assert_receive {:mcp_subscription, ^worker,
                    {:ok,
                     %{
                       "method" => "notifications/events/heartbeat",
                       "params" => %{
                         "cursor" => "after",
                         "_meta" => %{@subscription_id => "events-request"}
                       }
                     }}},
                   2_000

    :ok = Subscription.continue(worker)
    send(waiting, {:deliver, {:gap, "reset"}})

    assert_receive {:mcp_subscription, ^worker,
                    {:ok,
                     %{
                       "method" => "notifications/events/active",
                       "params" => %{
                         "cursor" => "reset",
                         "truncated" => true,
                         "heartbeatMs" => 1_000
                       }
                     }}}

    pending = pull(worker)
    pending_monitor = Process.monitor(pending)
    :ok = Subscription.close(stream, {:cancelled, "finished"})
    :ok = Subscription.stop_worker(worker, monitor)
    assert_receive {:DOWN, ^pending_monitor, :process, ^pending, _reason}
    assert_receive {:closed, "events-request", {:cancelled, "finished"}}
    refute_received {:closed, _, _}
  end

  test "push handles recoverable errors, null cursors, and graceful termination" do
    runtime = runtime(position: %{"cursor" => nil, "truncated" => true})

    assert {:stream, stream} =
             dispatch(runtime, "events/stream", %{"name" => @descriptor["name"]})

    assert_receive {:opened, %{"cursor" => nil, "maxAgeMs" => nil, "heartbeatMs" => 30_000}, _}

    assert {:ok, %{"params" => %{"cursor" => nil, "truncated" => false}}} =
             Subscription.acknowledgement(stream)

    {worker, monitor} = Subscription.start_notification_worker(stream, self())

    send(pull(worker), {:deliver, {:gap, nil}})

    assert_receive {:mcp_subscription, ^worker,
                    {:ok,
                     %{
                       "method" => "notifications/events/active",
                       "params" => %{"cursor" => nil, "truncated" => false}
                     }}}

    send(pull(worker), {:deliver, {:error, Error.internal("Temporary upstream failure")}})

    assert_receive {:mcp_subscription, ^worker,
                    {:ok,
                     %{
                       "method" => "notifications/events/error",
                       "params" => %{"error" => %{"code" => -32_603}}
                     }}}

    send(pull(worker), {:deliver, {:event, occurrence(nil)}})

    assert_receive {:mcp_subscription, ^worker,
                    {:ok,
                     %{"method" => "notifications/events/event", "params" => %{"cursor" => nil}}}}

    error = Error.authorization(-32_024, "Access revoked")
    send(pull(worker), {:deliver, {:terminated, error}})

    assert_receive {:mcp_subscription, ^worker,
                    {:ok,
                     %{
                       "method" => "notifications/events/terminated",
                       "params" => %{"error" => %{"code" => -32_024}}
                     }}}

    :ok = Subscription.continue(worker)
    assert_receive {:mcp_subscription, ^worker, :closed}

    assert {:ok,
            %{
              "id" => "events-request",
              "result" => %{
                "resultType" => "complete",
                "_meta" => %{@subscription_id => "events-request"}
              }
            }} = Subscription.completion(stream)

    :ok = Subscription.close(stream, :complete)
    :ok = Subscription.stop_worker(worker, monitor)
    assert_receive {:closed, "events-request", :complete}
  end

  test "push validates source occurrences with the configured payload schema" do
    assert {:stream, stream} =
             dispatch(runtime(), "events/stream", %{"name" => @descriptor["name"]})

    {worker, monitor} = Subscription.start_notification_worker(stream, self())
    bad_event = occurrence(nil) |> put_in(["data", "count"], "not an integer")
    send(pull(worker), {:deliver, {:event, bad_event}})

    assert_receive {:mcp_subscription, ^worker, {:error, %Error{code: -32_603} = error}}
    :ok = Subscription.close(stream, {:error, error})
    :ok = Subscription.stop_worker(worker, monitor)
    assert_receive {:closed, "events-request", {:error, ^error}}
  end

  test "push is advertised by configured sources and validates admission before opening them" do
    name = @descriptor["name"]
    runtime = runtime()

    assert {:ok, %{"result" => %{"events" => [%{"name" => ^name, "delivery" => ["push"]}]}}} =
             dispatch(runtime, "events/list", %{})

    assert {:ok, %{"error" => %{"code" => -32_026, "data" => %{"value" => "poll"}}}} =
             dispatch(runtime, "events/poll", %{"name" => name})

    assert {:ok, %{"error" => %{"code" => -32_602}}} =
             dispatch(runtime, "events/stream", %{"name" => name, "heartbeatMs" => 0})

    assert {:ok, %{"error" => %{"code" => -32_024}}} =
             dispatch(runtime(authorize: fn _, _ -> :forbidden end), "events/stream", %{
               "name" => name
             })

    params = %{"name" => name, "arguments" => %{"region" => "west"}}
    assert %StreamableHTTP.Response{status: 400, body: mismatch} = http(runtime, params, [])
    assert %{"error" => %{"code" => -32_020}} = JSON.decode!(mismatch)

    assert %StreamableHTTP.Response{status: 400, body: mismatch} =
             http(runtime, params, [{"mcp-name", name}, {"mcp-param-region", "east"}])

    assert %{"error" => %{"code" => -32_020}} = JSON.decode!(mismatch)
    refute_received {:opened, _, _}

    assert %StreamableHTTP.StreamResponse{keepalive_ms: :infinity, subscription: stream} =
             http(runtime, params, [{"mcp-name", name}, {"mcp-param-region", "west"}])

    assert_receive {:opened, %{"arguments" => %{"region" => "west"}}, "events/stream"}
    :ok = Subscription.close(stream, :complete)
  end

  test "a direct push client receives the replay grant and can close the source" do
    runtime = runtime(position: %{"cursor" => "replayed"})
    assert {:ok, client} = Client.direct(runtime, protocol: "2026-07-28")
    assert {:ok, %{"events" => [descriptor]}} = Client.request(client, "events/list")
    arguments = %{"region" => "Région 1"}

    assert {:ok, %ClientSubscription{id: id, accepted: accepted} = stream} =
             EventsClient.open_push(client, descriptor, arguments, cursor: "saved")

    assert %{
             "cursor" => "replayed",
             "heartbeatMs" => 30_000,
             "_meta" => %{@subscription_id => ^id}
           } =
             accepted

    assert_receive {:opened, %{"cursor" => "saved", "arguments" => ^arguments}, "events/stream"}
    assert_receive {:pull, ^id, source}
    send(source, {:deliver, {:event, occurrence("after")}})

    assert {:notification, "notifications/events/event",
            %{"eventId" => "event-1", "cursor" => "after", "_meta" => %{@subscription_id => ^id}}} =
             ClientSubscription.next(stream, 1_000)

    assert :ok = ClientSubscription.close(stream)
    assert_receive {:closed, ^id, {:cancelled, "Closed by the client"}}
    refute_received {:closed, ^id, _reason}
    assert {:ok, %{"events" => [^descriptor]}} = Client.request(client, "events/list")
  end

  test "a direct push client drains buffered events before the source's terminal notification" do
    runtime = runtime(position: %{"cursor" => "before"})
    assert {:ok, client} = Client.direct(runtime, protocol: "2026-07-28")
    assert {:ok, %{"events" => [descriptor]}} = Client.request(client, "events/list")

    assert {:ok, %ClientSubscription{id: id} = stream} =
             EventsClient.open_push(client, descriptor, %{},
               max_buffer: 1,
               overflow: :drop_newest
             )

    assert_receive {:pull, ^id, source}
    send(source, {:deliver, {:event, occurrence("after")}})
    assert_receive {:pull, ^id, source}
    termination = %Error{code: -32_024, message: "Access revoked", kind: :authorization}
    send(source, {:deliver, {:terminated, termination}})
    assert_receive {:closed, ^id, :complete}

    assert {:notification, "notifications/events/event", %{"cursor" => "after"}} =
             ClientSubscription.next(stream, 1_000)

    assert {:notification, "notifications/events/terminated",
            %{"error" => %{"code" => -32_024, "message" => "Access revoked"}}} =
             ClientSubscription.next(stream, 1_000)

    assert {:closed, {:error, %Error{code: -32_024, message: "Access revoked"}}} =
             ClientSubscription.next(stream, 1_000)
  end

  test "a direct push owner exit abandons a pending source open" do
    runtime = runtime(wait_open?: true)

    owner =
      spawn(fn ->
        {:ok, client} = Client.direct(runtime, protocol: "2026-07-28")
        {:ok, %{"events" => [descriptor]}} = Client.request(client, "events/list")
        EventsClient.open_push(client, descriptor, %{})
      end)

    assert_receive {:opening, acquisition}
    assert {:links, [relay]} = Process.info(acquisition, :links)
    assert {:monitors, [{:process, stream}]} = Process.info(relay, :monitors)
    stream_monitor = Process.monitor(stream)

    Process.exit(owner, :kill)
    assert_receive {:DOWN, ^stream_monitor, :process, ^stream, :killed}, 2_000

    send(acquisition, :return_handle)
    assert_receive {:closed, _id, {:disconnected, {:opener_down, :killed}}}
  end

  test "a direct stream decoder failure rejects the grant and releases the source" do
    assert {:ok, client} = Client.direct(runtime(), protocol: "2026-07-28")

    assert {:error, %Error{kind: :transport, cause: {:throw, :bad_grant}} = error} =
             Client.open_stream(client, "events/stream", %{"name" => @descriptor["name"]},
               extension: Events,
               decode: fn :opening, _id, _grant -> throw(:bad_grant) end
             )

    assert_receive {:closed, _id, {:error, ^error}}
  end

  test "a direct push owner exit closes the acquired source while decoding the grant" do
    test = self()
    runtime = runtime()

    owner =
      spawn(fn ->
        {:ok, client} = Client.direct(runtime, protocol: "2026-07-28")

        Client.open_stream(client, "events/stream", %{"name" => @descriptor["name"]},
          extension: Events,
          decode: fn :opening, id, _grant ->
            send(test, {:decoding, id, self()})

            receive do
              :finish_decoding -> :ignore
            end
          end
        )
      end)

    assert_receive {:decoding, id, decoder}
    decoder_monitor = Process.monitor(decoder)

    Process.exit(owner, :kill)
    assert_receive {:DOWN, ^decoder_monitor, :process, ^decoder, :killed}
    assert_receive {:closed, ^id, {:disconnected, {:owner_down, :killed}}}
  end

  test "closing a direct push cancels a blocked event decoder and releases the source" do
    test = self()

    assert {:ok, client} =
             Client.direct(runtime(position: %{"cursor" => "before"}), protocol: "2026-07-28")

    decode = fn
      :opening, _id, %{"params" => params} ->
        {:acknowledge, params}

      :open, id, _notification ->
        Process.flag(:trap_exit, true)
        send(test, {:decoding, id, self()})

        receive do
          :finish_decoding -> :ignore
        end
    end

    assert {:ok, %ClientSubscription{id: id} = stream} =
             Client.open_stream(client, "events/stream", %{"name" => @descriptor["name"]},
               extension: Events,
               decode: decode
             )

    assert_receive {:pull, ^id, source}
    send(source, {:deliver, {:event, occurrence("after")}})
    assert_receive {:decoding, ^id, decoder}
    decoder_monitor = Process.monitor(decoder)

    assert :ok = ClientSubscription.close(stream)
    assert_receive {:closed, ^id, {:cancelled, "Closed by the client"}}
    assert_receive {:DOWN, ^decoder_monitor, :process, ^decoder, :killed}
  end

  defp runtime(opts \\ []) do
    source =
      {Source,
       %{
         owner: self(),
         position: Keyword.get(opts, :position, %{}),
         wait_open?: Keyword.get(opts, :wait_open?, false),
         wait_close?: Keyword.get(opts, :wait_close?, false)
       }}

    authorize = Keyword.get(opts, :authorize, fn _, _ -> :ok end)
    validator = Keyword.get(opts, :validator, Snodo.Schema.Validator.Basic)

    source = Keyword.get(opts, :source, source)

    extension =
      Events.extension(
        events: [{@descriptor, push: source, authorize: authorize}],
        validator: validator
      )

    Snodo.Server.Runtime.new(
      router: Snodo.Router.new(),
      protocols: [V2026_07_28],
      server_info: %{"name" => "push-test", "version" => "1"},
      extensions: [extension]
    )
  end

  defp dispatch(runtime, method, params, metadata \\ %{}) do
    MCPTest.dispatch(runtime,
      protocol: "2026-07-28",
      id: "events-request",
      method: method,
      params: params,
      transport_metadata: Map.put(metadata, :subscription_owner, self())
    )
  end

  defp http(runtime, params, headers) do
    body = %{
      "jsonrpc" => "2.0",
      "id" => "events-request",
      "method" => "events/stream",
      "params" => Map.put(params, "_meta", V2026_07_28.request_metadata(%{}))
    }

    request = %StreamableHTTP.Request{
      method: "POST",
      path: "/mcp",
      headers: [
        {"accept", "application/json, text/event-stream"},
        {"content-type", "application/json"},
        {"mcp-method", "events/stream"},
        {"mcp-protocol-version", "2026-07-28"} | headers
      ],
      body: JSON.encode!(body)
    }

    case StreamableHTTP.prepare(runtime, request) do
      {:ok, prepared} ->
        prepared = put_in(prepared.transport.metadata[:subscription_owner], self())
        StreamableHTTP.execute(runtime, prepared)

      {:response, response} ->
        response
    end
  end

  defp pull(worker) do
    :ok = Subscription.continue(worker)
    assert_receive {:pull, "events-request", puller}
    puller
  end

  defp occurrence(cursor) do
    %{
      "eventId" => "event-1",
      "timestamp" => "2026-12-26T20:00:00Z",
      "data" => %{"count" => 1},
      "cursor" => cursor
    }
  end
end
