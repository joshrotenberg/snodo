defmodule Snodo.ClientStdioExtensionStreamTest do
  use ExUnit.Case, async: true

  alias Snodo.Client
  alias Snodo.Client.Subscription
  alias Snodo.Error

  defmodule StreamExtension do
    use SnodoTest.TestExtensions.Definition,
      id: "com.example/streams",
      name: "com.example/stream"
  end

  @fixture Path.expand("fixtures/client_stdio_extension_stream.exs", __DIR__)

  setup do
    {:ok, client} =
      Client.connect({:stdio, System.find_executable("elixir"), [@fixture]},
        protocol: "2026-07-28"
      )

    on_exit(fn -> Client.close(client) end)
    assert {:ok, %{"cancelled" => []}} = Client.ping(client)
    %{client: client}
  end

  test "routes two streams independently and delivers termination behind a full buffer", %{
    client: client
  } do
    assert {:ok, %Subscription{accepted: %{"name" => "first", "cursor" => nil}} = first} =
             open(client, "first", max_buffer: 1, overflow: :drop_newest)

    assert {:ok, %Subscription{accepted: %{"name" => "second"}} = second} =
             open(client, "second")

    refute first.id == second.id

    assert {:ok, _result} = control(client, %{"emit" => "first"})
    assert {:ok, _result} = control(client, %{"emit" => "second"})
    assert {:ok, _result} = control(client, %{"terminate" => "first"})

    assert {:notification, "com.example/event", %{"name" => "first"}} =
             Subscription.next(first, 1_000)

    assert {:notification, "com.example/terminated", %{"code" => -32_024}} =
             Subscription.next(first, 1_000)

    assert {:closed, {:error, %Error{code: -32_024}}} = Subscription.next(first, 1_000)

    assert {:notification, "com.example/event", %{"name" => "second"}} =
             Subscription.next(second, 1_000)

    assert {:ok, _result} = control(client, %{"emit" => "second"})

    assert {:notification, "com.example/event", %{"name" => "second"}} =
             Subscription.next(second, 1_000)

    assert {:ok, %{"cancelled" => []}} = Client.ping(client)
  end

  test "close sends the original request ID and needs no final response", %{client: client} do
    assert {:ok, %Subscription{id: id} = subscription} = open(client, "Région 1")
    assert subscription.accepted["name"] == "Région 1"

    assert :ok = Subscription.close(subscription)
    assert {:ok, %{"cancelled" => [^id]}} = Client.ping(client)
    assert {:closed, {:error, %Error{kind: :transport}}} = Subscription.next(subscription, 1_000)
    assert :ok = Subscription.close(subscription)
    assert {:ok, %{"cancelled" => [^id]}} = Client.ping(client)
  end

  test "a grant tagged for another request cannot settle the opener", %{client: client} do
    assert {:error, %Error{code: -32_001}} = open(client, "unrelated", timeout: 100)
    assert {:ok, %{"cancelled" => [id]}} = Client.ping(client)
    assert is_integer(id)
  end

  test "a matching refusal reaches the opener without cancelling it", %{client: client} do
    assert {:error, %Error{code: -32_024, message: "Forbidden"}} = open(client, "refused")
    assert {:ok, %{"cancelled" => []}} = Client.ping(client)
  end

  test "a decoder exception cancels only its stream", %{client: client} do
    decode = fn
      :open, _id, _message -> raise "decoder failed"
      phase, id, message -> decode_frame(phase, id, message)
    end

    assert {:ok, %Subscription{id: id} = faulty} = open(client, "faulty", decode: decode)
    assert {:ok, healthy} = open(client, "healthy")
    assert {:ok, _result} = control(client, %{"emit" => "faulty"})
    assert {:ok, _result} = control(client, %{"emit" => "healthy"})

    assert {:closed, {:error, %Error{cause: {:error, %RuntimeError{message: "decoder failed"}}}}} =
             Subscription.next(faulty, 1_000)

    assert {:notification, "com.example/event", %{"name" => "healthy"}} =
             Subscription.next(healthy, 1_000)

    assert {:ok, %{"cancelled" => [^id]}} = Client.ping(client)
  end

  defp open(client, name, opts \\ []) do
    opts = Keyword.put_new(opts, :decode, &decode_frame/3)
    opts = Keyword.put(opts, :extension, StreamExtension)
    Client.open_stream(client, "com.example/stream", %{"name" => name}, opts)
  end

  defp control(client, params), do: Client.request(client, "ping", params)

  defp decode_frame(:opening, _id, %{"method" => "com.example/active", "params" => params}),
    do: {:acknowledge, params}

  defp decode_frame(:open, _id, %{
         "method" => "com.example/terminated" = method,
         "params" => params
       }) do
    error = %Error{code: params["code"], message: "Terminated", kind: :protocol}
    {:terminate, method, params, error}
  end

  defp decode_frame(:open, _id, %{"method" => method, "params" => params}),
    do: {:notification, method, params}

  defp decode_frame(_phase, _id, _message), do: :ignore
end
