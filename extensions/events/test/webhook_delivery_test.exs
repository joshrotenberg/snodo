defmodule Snodo.Extensions.Events.WebhookDeliveryTest do
  use ExUnit.Case, async: true

  alias Snodo.Context

  alias Snodo.Extensions.Events.Webhook.{
    Admission,
    Delivery,
    Message,
    RouteOutcome,
    SubscriptionKey,
    SubscriptionStore,
    Worker
  }

  alias Snodo.Protocol.V2026_07_28
  alias Snodo.Transport.Context, as: TransportContext

  @url "https://receiver.example/hooks?route=counter"
  @name "counter.changed"

  defmodule LostRetirementReply do
    @moduledoc false
    use GenServer

    def start_link(observer), do: GenServer.start_link(__MODULE__, observer)

    @impl true
    def init(observer), do: {:ok, observer}

    @impl true
    def handle_call({:sign_and_retire, scope, _lease, message, outcome}, {caller, _tag}, observer) do
      true = RouteOutcome.commit(outcome, :retired)
      send(observer, {:retirement_committed, scope, message.id, caller})
      {:noreply, observer}
    end

    def handle_call({:put, record, ttl, {:immediate, outcome, reply_to}}, _from, observer) do
      refreshed = %{record | lease: make_ref(), deadline: ttl, previous_secret: {"previous", ttl}}
      reply = {:ok, :refreshed, refreshed}
      send(reply_to, {:snodo_stored_lease, reply_to, reply})
      true = RouteOutcome.commit(outcome, :stored_lease)
      send(observer, {:refresh_committed, refreshed})
      {:noreply, observer}
    end

    @impl true
    def handle_cast({:finish_retirement, scope, id, caller, nil}, observer) do
      send(observer, {:retirement_released, scope, id, caller})
      {:noreply, observer}
    end
  end

  setup do
    clock = :atomics.new(1, [])
    time = fn -> {:atomics.get(clock, 1), System.system_time(:millisecond)} end
    store = start_supervised!({SubscriptionStore, clock: time})

    admission =
      Admission.new!(store,
        get_principal: fn context -> context.auth["sub"] end,
        authorize: fn @name, %{}, _context -> :ok end,
        allowlist: [{"alice", @url}]
      )

    assert {:ok, :created, record} = subscribe(admission, secret(7))

    assert {:ok, message} =
             Message.new(record.key.id, %{
               "eventId" => "counter-1",
               "name" => @name,
               "timestamp" => "2026-12-27T00:00:00Z",
               "data" => %{"value" => 1},
               "cursor" => "before"
             })

    %{store: store, record: record, message: message, admission: admission, clock: clock}
  end

  test "sends the same bytes and ID with current secrets on each attempt", fixture do
    %{store: store, record: record, message: message, admission: admission} = fixture
    owner = self()

    authorize = fn key ->
      assert key.principal == "alice"
      assert key.url == @url
      send(owner, :authorized)
      :ok
    end

    sender = fn status ->
      fn url, request ->
        send(owner, {:post, url, request})
        {:ok, status}
      end
    end

    assert {:retry, :http_5xx} =
             Delivery.attempt(store, record, message, authorize: authorize, send: sender.(503))

    assert_receive :authorized
    assert_receive {:post, @url, %{method: :post} = first}
    assert %{"eventId" => "counter-1", "cursor" => "before"} = JSON.decode!(first.body)
    assert [_single] = signatures(first)

    assert {:ok, :refreshed, refreshed} = subscribe(admission, secret(11))
    assert refreshed.lease == record.lease

    assert :acknowledged =
             Delivery.attempt(store, record, message, authorize: authorize, send: sender.(204))

    assert_receive :authorized
    assert_receive {:post, @url, %{method: :post} = retry}
    assert retry.body == first.body
    first_headers = Map.new(first.headers)
    retry_headers = Map.new(retry.headers)
    assert retry_headers["webhook-id"] == first_headers["webhook-id"]

    timestamp = String.to_integer(retry_headers["webhook-timestamp"])

    assert {:ok, expected} =
             Message.sign(message, secret(11), timestamp: timestamp, previous_secret: secret(7))

    assert retry.headers == expected.headers
    assert [_current, _previous] = signatures(retry)
  end

  test "classifies acknowledgements, final abandonments, and retryable responses", %{
    store: store,
    record: record,
    message: message
  } do
    for {response, expected} <- [
          {{:ok, 200}, :acknowledged},
          {{:ok, 299}, :acknowledged},
          {{:ok, 307}, {:retry, :http_4xx}},
          {{:ok, 401}, {:retry, :http_4xx}},
          {{:ok, 410}, {:abandon, :gone}},
          {{:ok, 413}, {:abandon, :payload_too_large}},
          {{:ok, 425}, {:retry, :http_4xx}},
          {{:ok, 503}, {:retry, :http_5xx}},
          {{:error, :connection_refused}, {:retry, :connection_refused}},
          {{:error, :timeout}, {:retry, :timeout}},
          {{:error, :tls_error}, {:retry, :tls_error}},
          {{:ok, 103}, {:error, :invalid_sender_response}},
          {{:ok, 600}, {:error, :invalid_sender_response}},
          {{:error, "unexpected sender details"}, {:error, :invalid_sender_response}}
        ] do
      assert ^expected =
               Delivery.attempt(store, record, message,
                 authorize: fn _ -> :ok end,
                 send: fn @url, _ -> response end
               )
    end
  end

  test "blocks revoked access and mismatched messages before calling the sender", %{
    store: store,
    record: record,
    message: message
  } do
    sender = fn _, _ -> flunk("sender called for an ineligible delivery") end

    assert {:error, :forbidden} =
             Delivery.attempt(store, record, message,
               authorize: fn _ -> :forbidden end,
               send: sender
             )

    assert {:error, :invalid_authorization} =
             Delivery.attempt(store, record, message, authorize: fn _ -> true end, send: sender)

    assert {:ok, other} = Message.new("sub_other", %{"type" => "gap"})

    assert {:error, :invalid_message} =
             Delivery.attempt(store, record, other, authorize: fn _ -> :ok end, send: sender)
  end

  test "sender exceptions and exits return a sanitized retry outcome", %{
    store: store,
    record: record,
    message: message
  } do
    for sender <- [
          fn _, _ -> raise "unexpected HTTP client exception" end,
          fn _, _ -> exit({:timeout, "unexpected HTTP client call details"}) end
        ] do
      assert {:retry, :connection_refused} =
               Delivery.attempt(store, record, message,
                 authorize: fn _ -> :ok end,
                 send: sender
               )
    end
  end

  test "blocks expired and replaced leases without sending", fixture do
    %{store: store, record: record, message: message, admission: admission, clock: clock} =
      fixture

    :atomics.put(clock, 1, 60_000)
    sender = fn _, _ -> flunk("sender called for an inactive lease") end
    opts = [authorize: fn _ -> :ok end, send: sender]

    assert {:error, :inactive_subscription} = Delivery.attempt(store, record, message, opts)
    assert {:ok, :created, replacement} = subscribe(admission, secret(11))
    assert replacement.key.id == record.key.id
    assert {:error, :inactive_subscription} = Delivery.attempt(store, record, message, opts)
  end

  test "event retirement claims the exact lease and signs with committed secrets", fixture do
    %{store: store, record: record, admission: admission} = fixture
    assert {:ok, :refreshed, _renewal} = subscribe(admission, secret(11))
    caller = self()

    authorize = fn key ->
      assert key == record.key
      assert :not_found = SubscriptionStore.get(store, key)
      :ok
    end

    sender = fn @url, attempt ->
      send(caller, {:notice, attempt})
      {:ok, 503}
    end

    assert {:error, :event_open} =
             Delivery.retire_event(store, record, authorize: authorize, send: sender)

    refute_received {:notice, _attempt}
    assert :ok = SubscriptionStore.set_event_admission(store, @name, :closed)

    assert {:ok, {:retry, :http_5xx}} =
             Delivery.retire_event(store, record, authorize: authorize, send: sender)

    assert_receive {:notice, attempt}
    headers = Map.new(attempt.headers)
    assert headers["x-mcp-subscription-id"] == record.key.id

    assert %{
             "type" => "terminated",
             "error" => %{"code" => -32_023, "data" => %{"kind" => "event"}}
           } =
             JSON.decode!(attempt.body)

    message = %Message{
      id: headers["webhook-id"],
      subscription_id: record.key.id,
      body: attempt.body
    }

    assert {:ok, ^attempt} =
             Message.sign(message, secret(11),
               previous_secret: secret(7),
               timestamp: String.to_integer(headers["webhook-timestamp"])
             )

    assert :ok = SubscriptionStore.set_event_admission(store, @name, :open)
    assert {:ok, :created, replacement} = subscribe(admission, secret(15))
    assert :ok = SubscriptionStore.set_event_admission(store, @name, :closed)

    assert {:error, :inactive_subscription} =
             Delivery.retire_event(store, record, authorize: authorize, send: sender)

    assert {:ok, ^replacement} = SubscriptionStore.get(store, replacement.key)
    refute_received {:notice, _attempt}

    assert {:ok, {:retry, :http_5xx}} =
             Delivery.retire_event(store, replacement.key, authorize: authorize, send: sender)

    assert_receive {:notice, _attempt}
  end

  test "a legacy retirement call leaves the retry budget available", %{
    store: store,
    record: record
  } do
    key = record.key
    error = Snodo.Error.to_json_rpc(Snodo.Extensions.Events.Catalog.not_found_error())
    assert {:ok, message} = Message.new(key.id, %{"type" => "terminated", "error" => error})
    assert :ok = SubscriptionStore.set_event_admission(store, @name, :closed)

    assert {:ok, {^key, _signed}, nil} =
             SubscriptionStore.sign_and_retire(store, record, message)

    assert :sys.get_state(store).retirements == %{}
  end

  test "a committed retirement releases its retry reservation when the reply is lost",
       %{record: record} do
    observer = self()
    store = start_supervised!({LostRetirementReply, observer})

    assert {:error, :notice_unavailable} =
             Delivery.retire_event(store, record,
               authorize: fn _key -> flunk("a lost reply cannot authorize delivery") end,
               send: fn _, _ -> flunk("a lost reply cannot deliver a notice") end
             )

    assert_receive {:retirement_committed, scope, id, ^observer}
    assert_receive {:retirement_released, ^scope, ^id, ^observer}
  end

  test "creating a same-key lease cancels its previous termination retry", fixture do
    %{store: store, record: original, admission: admission} = fixture
    owner = self()
    authorize = fn _key -> :ok end

    assert {:ok, control_key} = SubscriptionKey.new("alice", @url, @name, %{"other" => true})

    assert {:ok, :created, control} =
             SubscriptionStore.put_verified(store, control_key, secret(7))

    assert :ok = SubscriptionStore.set_event_admission(store, @name, :closed)

    for {record, tag} <- [{original, :original}, {control, :control}] do
      attempts = :atomics.new(1, [])

      sender = fn @url, notice ->
        case {tag, :atomics.add_get(attempts, 1, 1)} do
          {:original, 2} ->
            send(owner, {:retry_queued, self()})

            receive do
              :dispatch ->
                send(owner, {:original, notice})
                {:ok, 204}
            end

          {_, 1} ->
            send(owner, {tag, notice})
            {:ok, 503}

          {:control, _retry} ->
            send(owner, {:control, notice})
            {:ok, 204}
        end
      end

      assert {:ok, {:retry, :http_5xx}} =
               Delivery.retire_event(store, record, authorize: authorize, send: sender)
    end

    assert_receive {:original, _first_original}
    assert_receive {:control, first_control}
    lease = original.lease

    assert %{retry_pid: retry_pid} =
             :sys.get_state(store).retirements
             |> Map.values()
             |> Enum.find(&match?(%{record: %{lease: ^lease}}, &1))

    assert is_pid(retry_pid) and Process.alive?(retry_pid)
    monitor = Process.monitor(retry_pid)
    assert_receive {:retry_queued, ^retry_pid}, 6_000
    assert :ok = SubscriptionStore.set_event_admission(store, @name, :open)
    assert {:ok, :created, replacement} = subscribe(admission, secret(15))
    assert replacement.key.id == original.key.id
    assert replacement.lease != original.lease
    refute Process.alive?(retry_pid)
    assert_receive {:DOWN, ^monitor, :process, ^retry_pid, :killed}
    send(retry_pid, :dispatch)

    assert_receive {:control, retry}, 6_000
    assert retry.body == first_control.body
    assert Map.new(retry.headers)["webhook-id"] == Map.new(first_control.headers)["webhook-id"]
    refute_received {:original, _retry}
    assert {:ok, ^replacement} = SubscriptionStore.get(store, replacement.key)
  end

  test "stopping the store cancels a termination retry waiting on authorization", fixture do
    %{store: store, record: record} = fixture
    owner = self()
    assert :ok = SubscriptionStore.set_event_admission(store, @name, :closed)

    authorize = fn _key ->
      if self() != owner do
        send(owner, {:authorizing, self()})

        receive do
          :resume -> :ok
        end
      end

      :ok
    end

    assert {:ok, {:retry, :http_5xx}} =
             Delivery.retire_event(store, record,
               authorize: authorize,
               send: fn @url, _notice -> {:ok, 503} end
             )

    assert_receive {:authorizing, retry_pid}, 6_000
    monitor = Process.monitor(retry_pid)
    assert :ok = stop_supervised(SubscriptionStore)
    assert_receive {:DOWN, ^monitor, :process, ^retry_pid, :killed}
  end

  test "a notice releases its slot when the next delay would exceed its window", fixture do
    %{store: store, record: original} = fixture
    assert :ok = SubscriptionStore.set_event_admission(store, @name, :closed)

    sender = fn @url, _notice ->
      :sys.replace_state(store, fn state ->
        [{id, notice}] = Map.to_list(state.retirements)
        deadline = System.monotonic_time(:millisecond) + 100
        put_in(state.retirements[id], %{notice | deadline: deadline})
      end)

      {:ok, 503}
    end

    assert {:ok, {:retry, :http_5xx}} =
             Delivery.retire_event(store, original, authorize: fn _ -> :ok end, send: sender)

    assert :sys.get_state(store).retirements == %{}
  end

  test "expiry keeps the sender monitor until shutdown is confirmed", fixture do
    %{store: store, record: original} = fixture
    assert :ok = SubscriptionStore.set_event_admission(store, @name, :closed)

    assert {:ok, {:retry, :http_5xx}} =
             Delivery.retire_event(store, original,
               authorize: fn _key -> :ok end,
               send: fn @url, _notice -> {:ok, 503} end
             )

    [{id, %{timer: timer, retry_pid: pid}}] = Map.to_list(:sys.get_state(store).retirements)
    hold_store_message(store, {:retry_down, pid})

    try do
      send(store, {:timeout, timer, {:retirement_window, id}})
      assert_receive :holding_retry_down
    after
      send(store, :resume_retirement)
    end

    assert :sys.get_state(store).retirements == %{}
  end

  test "only a committed same-key activation stops retirement retries", fixture do
    %{store: store, record: original} = fixture
    key = original.key
    assert :ok = SubscriptionStore.set_event_admission(store, @name, :closed)

    assert {:ok, {:retry, :http_5xx}} =
             Delivery.retire_event(store, original,
               authorize: fn _key -> :ok end,
               send: fn @url, _notice -> {:ok, 503} end
             )

    [%{retry_pid: retry_pid}] = Map.values(:sys.get_state(store).retirements)
    monitor = Process.monitor(retry_pid)
    assert :ok = SubscriptionStore.set_event_admission(store, @name, :open)
    assert {:ok, nil, pending} = SubscriptionStore.reserve(store, key, secret(11), 60_000)
    assert {:ok, ^pending} = SubscriptionStore.abort_activation(store, pending)
    assert Process.alive?(retry_pid)

    assert {:ok, nil, replacement} = SubscriptionStore.reserve(store, key, secret(15), 60_000)

    worker =
      start_supervised!(
        {Worker,
         store: store,
         record: replacement,
         authorize: fn _key -> :ok end,
         send: fn _, _ -> flunk("no events have been enqueued") end}
      )

    assert Process.alive?(retry_pid)
    outcome = RouteOutcome.new(5_000)

    assert {:ok, _reply} =
             SubscriptionStore.commit_activation(store, replacement, outcome, nil, false)

    assert_receive {:DOWN, ^monitor, :process, ^retry_pid, :killed}
    assert {:ok, ^worker} = SubscriptionStore.worker(store, replacement)
  end

  test "a retirement retry stops using the previous secret at lease expiry", fixture do
    %{store: store, record: record, clock: clock} = fixture
    observer = self()

    assert {:ok, :refreshed, rotated} =
             SubscriptionStore.put_verified(store, record.key, secret(15), 60_000)

    assert :ok = SubscriptionStore.set_event_admission(store, @name, :closed)
    attempts = :atomics.new(1, [])

    sender = fn @url, notice ->
      send(observer, {:signed_notice, notice})
      if :atomics.add_get(attempts, 1, 1) == 1, do: {:ok, 503}, else: {:ok, 204}
    end

    assert {:ok, {:retry, :http_5xx}} =
             Delivery.retire_event(store, rotated, authorize: fn _key -> :ok end, send: sender)

    assert_receive {:signed_notice, initial}
    assert length(signatures(initial)) == 2
    :atomics.put(clock, 1, rotated.deadline)

    assert_receive {:signed_notice, retry}, 6_000
    assert length(signatures(retry)) == 1
    assert retry.body == initial.body
    assert Map.new(retry.headers)["webhook-id"] == Map.new(initial.headers)["webhook-id"]
  end

  test "a timed-out replacement keeps the predecessor's signed but unsent last retry", fixture do
    %{store: store, record: original} = fixture
    observer = self()
    key = original.key
    assert :ok = SubscriptionStore.set_event_admission(store, @name, :closed)
    attempts = :atomics.new(1, [])

    authorize = fn _key -> :ok end

    sender = fn @url, notice ->
      case :atomics.add_get(attempts, 1, 1) do
        1 ->
          send(observer, {:notice, notice})
          {:ok, 503}

        2 ->
          send(observer, {:retry_queued, self()})

          receive do
            :dispatch ->
              send(observer, {:notice, notice})
              {:ok, 204}
          end

        _resumed ->
          send(observer, {:notice, notice})
          {:ok, 204}
      end
    end

    assert {:ok, {:retry, :http_5xx}} =
             Delivery.retire_event(store, original, authorize: authorize, send: sender)

    assert_receive {:notice, first}
    assert %{retirements: retirements} = :sys.get_state(store)

    [{id, %{retry_pid: old_retry, progress: {:waiting, due_at, _delays}}}] =
      Map.to_list(retirements)

    :sys.replace_state(store, fn state ->
      update_in(state.retirements[id], fn notice ->
        %{notice | deadline: due_at + 8_000, progress: {:waiting, due_at, [5_000]}}
      end)
    end)

    monitor = Process.monitor(old_retry)
    assert_receive {:retry_queued, ^old_retry}, 6_000
    assert :ok = SubscriptionStore.set_event_admission(store, @name, :open)
    outcome = RouteOutcome.new(10_000)

    activation =
      Task.async(fn ->
        assert {:ok, nil, replacement} = SubscriptionStore.reserve(store, key, secret(11), 60_000)
        send(observer, {:reserved, replacement})

        receive do
          :commit -> SubscriptionStore.commit_activation(store, replacement, outcome, nil, false)
        end
      end)

    assert_receive {:reserved, replacement}

    worker =
      start_supervised!(
        {Worker,
         store: store,
         record: replacement,
         authorize: authorize,
         send: fn _, _ -> flunk("a provisional replacement cannot deliver an event") end}
      )

    hold_store_message(store, {:retry_down, old_retry})

    try do
      send(activation.pid, :commit)
      assert_receive :holding_retry_down
      assert RouteOutcome.resolve(outcome, {:error, :deadline}) == {:error, :deadline}
    after
      send(store, :resume_retirement)
    end

    assert :not_found = Task.await(activation)
    assert_receive {:DOWN, ^monitor, :process, ^old_retry, :killed}
    assert_receive {:notice, retry}, 3_000
    assert retry.body == first.body
    assert Map.new(retry.headers)["webhook-id"] == Map.new(first.headers)["webhook-id"]
    assert :ok = SubscriptionStore.await_worker(worker)
    assert :not_found = SubscriptionStore.get(store, key)
    RouteOutcome.close(outcome)
  end

  test "a timed-out direct replacement keeps an acknowledged notice settled", fixture do
    %{store: store, record: original} = fixture
    observer = self()
    key = original.key
    assert :ok = SubscriptionStore.set_event_admission(store, @name, :closed)

    sender = fn @url, _notice ->
      if self() == observer do
        {:ok, 503}
      else
        send(observer, {:sending, self()})

        receive do
          :acknowledge -> {:ok, 204}
        end
      end
    end

    assert {:ok, {:retry, :http_5xx}} =
             Delivery.retire_event(store, key, authorize: fn _key -> :ok end, send: sender)

    assert_receive {:sending, retry_pid}, 6_000
    monitor = Process.monitor(retry_pid)
    assert :ok = SubscriptionStore.set_event_admission(store, @name, :open)
    hold_store_message(store, :direct_replacement)
    hold_store_message(store, {:retry_down, retry_pid})
    replacement = Task.async(fn -> SubscriptionStore.put_verified(store, key, secret(11)) end)

    try do
      assert_receive {:holding_direct_replacement, outcome}
      send(retry_pid, :acknowledge)
      assert_receive {:DOWN, ^monitor, :process, ^retry_pid, :normal}
      send(store, :resume_retirement)

      assert_receive :holding_retry_down

      assert {:error, :store_unavailable} =
               RouteOutcome.resolve(outcome, {:error, :store_unavailable})
    after
      send(store, :resume_retirement)
    end

    assert {:error, :store_unavailable} = Task.await(replacement)
    assert :not_found = SubscriptionStore.get(store, key)
    assert :sys.get_state(store).retirements == %{}
  end

  defp hold_store_message(store, match) do
    :ok = :sys.install(store, {make_ref(), &hold_retirement_message/3, {self(), match}})
  end

  defp hold_retirement_message(
         {observer, {:retry_down, pid}},
         {:in, {:DOWN, _, :process, pid, _}},
         _
       ) do
    send(observer, :holding_retry_down)
    await_retirement_resume()
  end

  defp hold_retirement_message(
         {observer, :direct_replacement},
         {:in, {:"$gen_call", _, {:put, _, _, {:immediate, outcome, _}}}},
         _
       ) do
    send(observer, {:holding_direct_replacement, outcome})
    await_retirement_resume()
  end

  defp hold_retirement_message(state, _event, _process), do: state

  defp await_retirement_resume do
    receive do
      :resume_retirement -> :done
    after
      2_000 -> :done
    end
  end

  test "an expired manual write cannot claim an unresolved receipt" do
    outcome = RouteOutcome.new(0)

    try do
      refute RouteOutcome.commit_before_deadline(outcome, :stored_lease)

      assert RouteOutcome.resolve(outcome, {:error, :store_unavailable}) ==
               {:error, :store_unavailable}
    after
      RouteOutcome.close(outcome)
    end
  end

  test "a local refresh cancelled before its receipt leaves the secret untouched", fixture do
    %{store: store, record: record} = fixture
    outcome = RouteOutcome.new(5_000)
    reply_to = :erlang.alias()
    candidate = %{record | secret: secret(15)}

    try do
      assert RouteOutcome.resolve(outcome, :cancelled) == :cancelled

      assert {:error, :store_unavailable} =
               GenServer.call(store, {:put, candidate, 60_000, {:immediate, outcome, reply_to}})

      assert {:ok, ^record} = SubscriptionStore.get(store, record.key)
    after
      :erlang.unalias(reply_to)
      RouteOutcome.close(outcome)
    end
  end

  test "a local refresh recovers the exact committed record after a lost reply", %{record: record} do
    store = start_supervised!({LostRetirementReply, self()})
    next_secret = secret(15)

    assert {:ok, :refreshed, refreshed} =
             SubscriptionStore.put_verified(store, record.key, next_secret, 60_000)

    assert_receive {:refresh_committed, ^refreshed}
    assert refreshed.secret == next_secret
    assert refreshed.previous_secret == {"previous", 60_000}
    refute_received {:snodo_stored_lease, _, _}
  end

  test "a signing call timeout remains retryable", %{store: store, record: record} do
    assert :ok = :sys.suspend(store)

    try do
      assert {:retry, :timeout} =
               SubscriptionStore.sign_retirement_retry(store, record.key, "msg_terminated_test")
    after
      :ok = :sys.resume(store)
    end

    assert :not_found =
             SubscriptionStore.sign_retirement_retry(store, record.key, "msg_terminated_test")
  end

  test "a retirement retry rechecks consent before sending", %{store: store, record: record} do
    observer = self()
    key = record.key
    assert :ok = SubscriptionStore.set_event_admission(store, @name, :closed)

    authorize = fn ^key ->
      if self() == observer do
        :ok
      else
        send(observer, {:consent_checked, self()})
        :forbidden
      end
    end

    sender = fn @url, _notice ->
      send(observer, :posted)
      {:ok, 503}
    end

    assert {:ok, {:retry, :http_5xx}} =
             Delivery.retire_event(store, record, authorize: authorize, send: sender)

    assert_receive :posted
    [%{retry_pid: retry_pid}] = Map.values(:sys.get_state(store).retirements)
    monitor = Process.monitor(retry_pid)
    assert_receive {:consent_checked, ^retry_pid}, 6_000
    assert_receive {:DOWN, ^monitor, :process, ^retry_pid, :normal}
    refute_received :posted
  end

  test "the retirement retry deadline stops a task waiting on consent", fixture do
    %{store: store, record: record} = fixture
    observer = self()
    assert :ok = SubscriptionStore.set_event_admission(store, @name, :closed)

    authorize = fn _key ->
      if self() == observer do
        :ok
      else
        send(observer, {:blocked_on_consent, self()})

        receive do
          :continue -> :ok
        end
      end
    end

    sender = fn @url, _notice ->
      send(observer, :posted)
      {:ok, 503}
    end

    assert {:ok, {:retry, :http_5xx}} =
             Delivery.retire_event(store, record, authorize: authorize, send: sender)

    assert_receive :posted
    assert_receive {:blocked_on_consent, retry_pid}, 6_000
    monitor = Process.monitor(retry_pid)
    [{scope, %{timer: timer}}] = Map.to_list(:sys.get_state(store).retirements)
    assert is_integer(:erlang.read_timer(timer))
    hold_store_message(store, {:retry_down, retry_pid})

    try do
      send(store, {:timeout, timer, {:retirement_window, scope}})
      assert_receive {:DOWN, ^monitor, :process, ^retry_pid, :killed}
      assert_receive :holding_retry_down
    after
      send(store, :resume_retirement)
    end

    assert :sys.get_state(store).retirements == %{}
    refute_received :posted
  end

  test "event retirement preserves receiver consent through authorization errors", fixture do
    %{store: store, record: original, admission: admission} = fixture

    for {record, authorize, outcome} <- [
          {original, fn _key -> :forbidden end, :forbidden},
          {:replacement, fn _key -> raise "receiver consent lookup failed" end,
           :invalid_authorization}
        ] do
      record =
        case record do
          :replacement ->
            assert :ok = SubscriptionStore.set_event_admission(store, @name, :open)
            assert {:ok, :created, current} = subscribe(admission, secret(15))
            current

          original ->
            original
        end

      assert :ok = SubscriptionStore.set_event_admission(store, @name, :closed)

      assert {:ok, {:error, ^outcome}} =
               Delivery.retire_event(store, record,
                 authorize: authorize,
                 send: fn _, _ -> flunk("notice sent without receiver consent") end
               )

      assert :not_found = SubscriptionStore.get(store, record.key)
    end
  end

  test "retirement authorizes the stored key and contains a sender throw", %{store: store} do
    assert {:ok, key} = SubscriptionKey.new("alice", @url, @name, %{"value" => 1})
    assert {:ok, lookup} = SubscriptionKey.new("alice", @url, @name, %{"value" => 1.0})
    assert lookup.id == key.id
    assert {:ok, :created, _record} = SubscriptionStore.put_verified(store, key, secret(7), nil)
    assert :ok = SubscriptionStore.set_event_admission(store, @name, :closed)
    observer = self()

    assert {:ok, {:error, :invalid_sender_response}} =
             Delivery.retire_event(store, lookup,
               authorize: fn ^key -> :ok end,
               send: fn @url, _attempt ->
                 send(observer, :notice_attempted)
                 throw("unexpected response")
               end
             )

    assert_received :notice_attempted
    assert :not_found = SubscriptionStore.get(store, key)
  end

  test "event retirement cancels a first activation before its grant is committed", %{
    store: store
  } do
    assert {:ok, key} = SubscriptionKey.new("alice", @url, "new.changed")
    assert {:ok, nil, pending} = SubscriptionStore.reserve(store, key, secret(7), nil)
    assert :ok = SubscriptionStore.set_event_admission(store, key.name, :closed)

    assert {:ok, :no_notice} =
             Delivery.retire_event(store, pending,
               authorize: fn _key -> flunk("uncommitted grant attempted authorization") end,
               send: fn _, _ -> flunk("uncommitted grant sent a notice") end
             )

    assert :not_found = SubscriptionStore.get(store, key)
  end

  test "a timed out retirement queued at the store cannot remove the lease later", %{
    store: store,
    record: record
  } do
    assert :ok = SubscriptionStore.set_event_admission(store, @name, :closed)
    :ok = :sys.suspend(store)

    try do
      assert {:error, :store_unavailable} =
               Delivery.retire_event(store, record,
                 authorize: fn _key -> flunk("uncommitted retirement attempted authorization") end,
                 send: fn _, _ -> flunk("uncommitted retirement sent a notice") end
               )
    after
      :ok = :sys.resume(store)
    end

    assert {:ok, ^record} = SubscriptionStore.get(store, record.key)
  end

  test "reports store unavailability without sending", %{
    store: store,
    record: record,
    message: message
  } do
    assert :ok = stop_supervised(SubscriptionStore)

    assert {:error, :store_unavailable} =
             Delivery.attempt(store, record, message,
               authorize: fn _ -> :ok end,
               send: fn _, _ -> flunk("sender called while the store is unavailable") end
             )
  end

  defp subscribe(admission, secret) do
    params = %{
      "name" => @name,
      "ttlMs" => 60_000,
      "delivery" => %{"mode" => "webhook", "url" => @url, "secret" => secret}
    }

    context = %Context{
      protocol: V2026_07_28,
      protocol_version: "2026-07-28",
      transport: %TransportContext{},
      auth: %{"sub" => "alice"}
    }

    Admission.subscribe(admission, params, context)
  end

  defp signatures(attempt) do
    attempt.headers |> Map.new() |> Map.fetch!("webhook-signature") |> String.split(" ")
  end

  defp secret(byte), do: "whsec_" <> Base.encode64(:binary.copy(<<byte>>, 32))
end
