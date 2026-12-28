# Mixless, public APIs only. No test/support imports or external services.
project = Path.expand("../..", __DIR__)
ebin = System.get_env("SNODO_EBIN") || Path.join(project, "_build/dev/lib/snodo/ebin")
true = Code.prepend_path(ebin)

events_ebin =
  System.get_env("SNODO_EVENTS_EBIN") ||
    Path.join(project, "extensions/events/_build/dev/lib/snodo_events/ebin")

true = Code.prepend_path(events_ebin)
{:ok, _applications} = Application.ensure_all_started(:snodo)

defmodule SchemaFixture.Input do
  @moduledoc false
  alias Snodo.Elicitation
  alias Snodo.Prompt
  alias Snodo.Result
  alias Snodo.Roots
  alias Snodo.Sampling

  def resolve(context, complete) do
    request = label_request()

    case Elicitation.response(context, "label", request) do
      :missing -> {:ok, Result.input_required(input_requests: %{"label" => request})}
      {:ok, %{"action" => "accept", "content" => %{"label" => label}}} -> {:ok, complete.(label)}
      {:ok, %{"action" => action}} -> {:ok, complete.(action)}
      {:error, error} -> {:error, error}
    end
  end

  # Deprecated by SEP-2577, still defined: the sampled text is untrusted
  # model output and the roots are client claims, echoed here as-is.
  def sample(context, complete) do
    request = summary_request()

    case Sampling.response(context, "summary", request) do
      :missing -> {:ok, Result.input_required(input_requests: %{"summary" => request})}
      {:ok, response} -> {:ok, complete.(sampled_text(response))}
      {:error, error} -> {:error, error}
    end
  end

  def roots(context, complete) do
    request = Roots.list()

    case Roots.response(context, "client_roots", request) do
      :missing -> {:ok, Result.input_required(input_requests: %{"client_roots" => request})}
      {:ok, %{"roots" => roots}} -> {:ok, complete.(Enum.map_join(roots, ",", & &1["uri"]))}
      {:error, error} -> {:error, error}
    end
  end

  # All three kinds in one result; each retry re-requests only what is missing.
  def every_kind(context, complete) do
    readers = [
      {"label", label_request(), &Elicitation.response/3},
      {"summary", summary_request(), &Sampling.response/3},
      {"client_roots", Roots.list(), &Roots.response/3}
    ]

    Enum.reduce_while(readers, {:ok, [], %{}}, fn {id, request, read}, {:ok, seen, missing} ->
      case read.(context, id, request) do
        :missing -> {:cont, {:ok, seen, Map.put(missing, id, request)}}
        {:ok, _response} -> {:cont, {:ok, seen ++ [id], missing}}
        {:error, error} -> {:halt, {:error, error}}
      end
    end)
    |> case do
      {:ok, seen, missing} when map_size(missing) == 0 -> {:ok, complete.(Enum.join(seen, ","))}
      {:ok, _seen, missing} -> {:ok, Result.input_required(input_requests: missing)}
      {:error, error} -> {:error, error}
    end
  end

  defp label_request do
    Elicitation.form("Provide a preview label", %{
      "type" => "object",
      "properties" => %{"label" => %{"type" => "string"}},
      "required" => ["label"]
    })
  end

  defp summary_request do
    Sampling.create_message([Prompt.message(:user, Prompt.text("Summarize the preview"))],
      max_tokens: 32
    )
  end

  defp sampled_text(%{"content" => %{"type" => "text", "text" => text}}), do: text
  defp sampled_text(%{"content" => _other}), do: "non-text"
end

defmodule SchemaFixture.Tool do
  @moduledoc false
  use Snodo.Tool,
    name: "schema_preview",
    title: "Schema preview",
    description: "Produces ordinary, input-required, and error preview results",
    icons: [%{"src" => "https://example.test/schema-preview.png", "mimeType" => "image/png"}],
    metadata: %{"com.example/tool" => %{"fixture" => true}}

  input_schema(%{
    "type" => "object",
    "properties" => %{"mode" => %{"type" => "string"}}
  })

  @impl true
  def call(%{"mode" => "progress"}, context) do
    for value <- [0, 50, 100] do
      :ok = Snodo.Progress.report(context, value, total: 100, message: "Schema stage #{value}")
    end

    {:ok, Snodo.Result.text("schema-progress-ok")}
  end

  def call(%{"mode" => "mrtr"}, context),
    do: SchemaFixture.Input.resolve(context, &Snodo.Result.text/1)

  def call(%{"mode" => "sampling"}, context),
    do: SchemaFixture.Input.sample(context, &Snodo.Result.text/1)

  def call(%{"mode" => "roots"}, context),
    do: SchemaFixture.Input.roots(context, &Snodo.Result.text/1)

  def call(%{"mode" => "every_kind"}, context),
    do: SchemaFixture.Input.every_kind(context, &Snodo.Result.text/1)

  def call(%{"mode" => "domain_error"}, _context),
    do: {:ok, Snodo.Result.error("Preview unavailable")}

  def call(%{"mode" => "protocol_error"}, _context),
    do: {:error, Snodo.Error.invalid_params("Invalid preview")}

  def call(_arguments, _context), do: {:ok, Snodo.Result.text("schema-preview-ok")}
end

defmodule SchemaFixture.Resource do
  @moduledoc false
  use Snodo.Resource,
    name: "schema_text",
    uri: "schema://text",
    description: "A read-only text resource",
    mime_type: "text/plain"

  @impl true
  def read(%{"uri" => uri}, _context),
    do: {:ok, Snodo.Result.resource_read(Snodo.Resource.text(uri, "schema-resource-ok"))}
end

defmodule SchemaFixture.InputResource do
  @moduledoc false
  use Snodo.Resource,
    name: "schema_input",
    uri: "schema://input",
    description: "A read-only input-required resource"

  @impl true
  def read(%{"uri" => uri}, context) do
    SchemaFixture.Input.resolve(
      context,
      &Snodo.Result.resource_read(Snodo.Resource.text(uri, &1))
    )
  end
end

defmodule SchemaFixture.Template do
  @moduledoc false
  use Snodo.Resource,
    name: "schema_template",
    uri_template: "schema://item/{id}",
    description: "A read-only URI-template resource"

  @impl true
  def read(%{"uri" => uri}, _context),
    do: {:ok, Snodo.Result.resource_read(Snodo.Resource.text(uri, "schema-template-ok"))}
end

defmodule SchemaFixture.Prompt do
  @moduledoc false
  use Snodo.Prompt,
    name: "schema_prompt",
    description: "An optionally interactive prompt with completion",
    arguments: [%{"name" => "mode", "description" => "plain or mrtr"}],
    completion_arguments: ["mode"]

  @impl true
  def render(%{"mode" => "mrtr"}, context), do: SchemaFixture.Input.resolve(context, &result/1)
  def render(_arguments, _context), do: {:ok, result("schema-prompt-ok")}

  @impl true
  def complete(%Snodo.Completion{value: value}, _context) do
    values = Enum.filter(["mrtr", "plain"], &String.starts_with?(&1, value))
    {:ok, Snodo.Result.completion(values, total: length(values), has_more: false)}
  end

  defp result(label),
    do: Snodo.Result.prompt_get(Snodo.Prompt.message(:user, Snodo.Prompt.text(label)))
end

defmodule SchemaFixture.Source do
  @moduledoc false
  @behaviour Snodo.Subscription.Source
  alias Snodo.Extensions.Events
  alias Snodo.Subscription.Event

  @impl true
  def open(filter, _context, _options) do
    {:ok, agent} =
      Agent.start_link(fn ->
        [
          Event.tools_list_changed(),
          Event.resource_updated("schema://text"),
          Events.list_changed_event()
        ]
      end)

    {:ok, filter, agent}
  end

  @impl true
  def next(agent, _options) do
    Agent.get_and_update(agent, fn
      [event | rest] -> {{:ok, event}, rest}
      [] -> {:closed, []}
    end)
  end

  @impl true
  def close(agent, _reason, _options) do
    if Process.alive?(agent), do: Agent.stop(agent)
    :ok
  end
end

defmodule SchemaFixture.Skills do
  @moduledoc false
  # One SEP-2640 skill with a subdirectory, so resources/directory/read has a
  # file and an inode/directory child to emit.
  use Snodo.Skills,
    entries: [
      [
        path: "schema-skill",
        metadata: %{"example.com/featured" => true},
        files: %{
          "SKILL.md" => "---\nname: schema-skill\ndescription: A wire-schema skill\n---\nBody\n",
          "references/NOTES.md" => "Notes\n"
        }
      ]
    ]
end

defmodule SchemaFixture.Server do
  @moduledoc false
  alias Snodo.Extensions.Events

  use Snodo.Server,
    name: "wire-schema-fixture",
    version: "1.0.0",
    protocols: [Snodo.Protocol.V2026_07_28],
    extensions: [SchemaFixture.Skills, Events.extension(events: [], list_changed: true)],
    capabilities:
      SchemaFixture.Skills.capabilities(%{
        "tools" => %{"listChanged" => true},
        "resources" => %{"subscribe" => true},
        "prompts" => %{},
        "completions" => %{},
        "extensions" => %{Events.id() => %{"listChanged" => true}}
      }),
    subscription_source: SchemaFixture.Source

  tool(SchemaFixture.Tool)
  resource(SchemaFixture.Resource)
  resource(SchemaFixture.InputResource)
  resource(SchemaFixture.Template)
  prompt(SchemaFixture.Prompt)
  for file <- SchemaFixture.Skills.resources(), do: resource(file)
end

defmodule SchemaFixture.Direct do
  @moduledoc false
  alias Snodo.Subscription

  def serve(runtime) do
    Enum.each(IO.stream(:stdio, :line), fn line ->
      case dispatch(runtime, JSON.decode!(line)) do
        {:ok, message} -> emit(message)
        {:stream, subscription} -> stream(subscription)
      end
    end)
  end

  # This JSON-lines direct adapter owns its sink exactly like a transport. The
  # core dispatch stays synchronous in the worker; the owner acknowledges each
  # report only after serializing and writing its notification.
  defp dispatch(runtime, raw) do
    sink = Snodo.Progress.sink(self())
    transport = %Snodo.Transport.Context{transport: :direct, metadata: %{progress_sink: sink}}
    task = Task.async(fn -> Snodo.Server.dispatch(runtime, raw, transport) end)

    try do
      await_dispatch(task, Snodo.Progress.state(sink))
    after
      Snodo.Progress.close(sink)
      if Process.alive?(task.pid), do: Task.shutdown(task, :brutal_kill)
    end
  end

  defp await_dispatch(task, state) do
    receive do
      {:"$gen_call", from, {:mcp_progress, _reference, report}} ->
        case Snodo.Progress.accept(state, from, report) do
          {:ok, notification, next_state} ->
            emit(notification)
            Snodo.Progress.reply(from, report, :ok)
            await_dispatch(task, next_state)

          {:error, reason} ->
            Snodo.Progress.reply(from, report, {:error, reason})
            await_dispatch(task, state)
        end

      {reference, outcome} when reference == task.ref ->
        Process.demonitor(reference, [:flush])
        outcome

      {:DOWN, reference, :process, _pid, reason} when reference == task.ref ->
        raise "direct fixture worker failed: #{inspect(reason)}"
    after
      8_000 -> raise "direct fixture dispatch timed out"
    end
  end

  defp stream(subscription) do
    {:ok, acknowledgement} = Subscription.acknowledgement(subscription)
    emit(acknowledgement)
    {worker, monitor} = Subscription.start_worker(subscription, self())

    try do
      drain(subscription, worker)
    after
      Subscription.close(subscription, :complete)
      Subscription.stop_worker(worker, monitor)
    end
  end

  defp drain(subscription, worker) do
    Subscription.continue(worker)

    receive do
      {:mcp_subscription, ^worker, {:ok, event}} ->
        {:ok, notification} = Subscription.notification(subscription, event)
        emit(notification)
        drain(subscription, worker)

      {:mcp_subscription, ^worker, :closed} ->
        {:ok, completion} = Subscription.completion(subscription)
        emit(completion)
    after
      5_000 -> raise "subscription fixture did not complete"
    end
  end

  defp emit(message), do: IO.puts(JSON.encode!(message))
end

runtime = SchemaFixture.Server.runtime()

case System.argv() do
  ["--direct"] ->
    SchemaFixture.Direct.serve(runtime)

  ["--stdio"] ->
    Snodo.Transport.Stdio.serve(runtime)

  ["--http"] ->
    {:ok, listener} = Snodo.Transport.StreamableHTTP.Server.start_link(runtime: runtime, port: 0)
    IO.puts(JSON.encode!(%{"url" => Snodo.Transport.StreamableHTTP.Server.url(listener)}))
    _input = IO.read(:stdio, :eof)
    :ok = GenServer.stop(listener)

  _arguments ->
    raise "usage: elixir fixture.exs --direct|--stdio|--http"
end
