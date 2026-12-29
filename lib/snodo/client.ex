defmodule Snodo.Client do
  @moduledoc """
  A client for MCP servers.

  `direct/2` dispatches to a runtime in the calling process. `connect/2` opens
  a stdio subprocess or a Streamable HTTP endpoint:

      {:ok, client} = Snodo.Client.direct(EchoServer.runtime())
      {:ok, client} = Snodo.Client.connect({:stdio, "elixir", ["echo_server.exs"]})
      {:ok, client} = Snodo.Client.connect({:http, "http://127.0.0.1:4000/mcp"})

      {:ok, [%{"name" => "echo"}]} = Snodo.Client.list_tools(client)

      {:ok, result} = Snodo.Client.call_tool(client, "echo", %{"text" => "hello"})
      result["content"]
      #=> [%{"type" => "text", "text" => "hello"}]

  The client builds each request, including the metadata the selected protocol
  dialect requires, and decodes the response into one of:

    * `{:ok, result}`: the JSON-RPC `result` object as the server sent it, with
      string keys. A `tools/call` result with `"isError" => true` is a
      successful response and arrives here.
    * `{:input_required, result}`: a multi round-trip request. Call again with
      `input_responses:` and, when the result carries a `"requestState"`,
      `request_state:`. See the interactive operations guide.
    * `{:error, %Snodo.Error{}}`: a JSON-RPC error or a transport failure. For a
      JSON-RPC error, `code`, `message`, and `data` are the server's, and
      `kind` is derived from the code: -32700 and -32600 are `:json_rpc`,
      -32601 and -32602 are `:protocol`, -32603 is `:execution`, and any other
      code is `:protocol`. Transport failures have `kind: :transport`: -32000
      when the connection is closed, unreachable, returns something that is
      not a JSON-RPC response, or returns a response over the transport's size
      limit, or loses an initialize-era HTTP session (HTTP 404 on a request
      carrying `Mcp-Session-Id` with `cause: :session_not_found`, see
      `connect/2`). A request timeout uses -32001.

  Each request takes a fresh integer ID, so one client can be used from many
  processes at once.

  The client speaks the protocol versions the server serves: the stateless
  `2026-07-28`, and the initialize-era `2025-11-25` and `2025-06-18`.
  `connect/2` settles the version before it returns: it probes with
  `server/discover`, and a server that does not answer as a 2026-07-28 server
  gets `initialize` with the highest initialize-era version instead. The
  `:protocol` option pins one version or narrows the list. On an
  initialize-era connection `session` holds what `initialize` returned, and
  the requests the server sends to the client (`elicitation/create`,
  `sampling/createMessage`, `roots/list`) are answered by the same
  `:input_handlers` that answer 2026-07-28 input requests.

  Pass `progress:` to a request to receive the server's progress
  notifications for it while it runs:

      Snodo.Client.call_tool(client, "index", %{}, progress: fn params ->
        IO.puts("\#{params["progress"]} of \#{params["total"]}")
      end)

  Install `input_handlers:` to answer a server's input requests inside the
  call instead of receiving `{:input_required, result}`: form and URL
  elicitation, and the deprecated sampling and roots requests:

      {:ok, client} =
        Snodo.Client.connect({:http, url},
          input_handlers: %{form: &MyUI.form/1, url: &MyUI.url/1, sampling: &MyModel.sample/1}
        )

  Open a `subscriptions/listen` stream with `listen/3` to receive change
  notifications as messages, or as a stream:

      {:ok, subscription} =
        Snodo.Client.listen(client, %{"resourceSubscriptions" => ["file:///notes.md"]})

      subscription
      |> Snodo.Client.Subscription.stream()
      |> Enum.each(fn
        {:notification, "notifications/resources/updated", %{"uri" => uri}} -> IO.puts(uri)
        other -> IO.inspect(other)
      end)
  """

  alias Snodo.Client.Cache
  alias Snodo.Client.Deadline
  alias Snodo.Client.Direct
  alias Snodo.Client.Handshake
  alias Snodo.Client.HTTP
  alias Snodo.Client.Input
  alias Snodo.Client.Page
  alias Snodo.Client.Response
  alias Snodo.Client.Session
  alias Snodo.Client.Stdio
  alias Snodo.Client.Subscription
  alias Snodo.Client.Transport
  alias Snodo.Error
  alias Snodo.Extension.Method, as: ExtensionMethod
  alias Snodo.Protocol.Profile
  alias Snodo.Server.Runtime
  alias Snodo.TraceContext
  alias Snodo.Transport.ParamHeaders

  require Logger

  @type response :: {:ok, map()} | {:input_required, map()} | {:error, Error.t()}
  @type list_kind :: :tools | :resources | :resource_templates | :prompts

  @typedoc """
  A kind of input request a handler answers: one of the two elicitation modes,
  or one of the sampling and roots requests SEP-2577 deprecates.
  """
  @type input_kind :: :form | :url | :sampling | :roots

  @typedoc """
  Answers one input request. Receives the request's `params` map and returns
  the response the server expects, or the reason the request was not answered.
  """
  @type input_handler :: (map() -> {:ok, map()} | {:error, term()})

  @typedoc "The `:input_handlers` option: at most one handler per kind."
  @type input_handlers :: %{optional(input_kind()) => input_handler()}
  @type target ::
          {:stdio, String.t(), [String.t()]}
          | {:http, String.t()}
          | {module(), term()}
  @type t :: %__MODULE__{
          transport: {module(), Transport.state()},
          protocol: String.t(),
          dialect: module(),
          session: Session.t() | nil,
          client_capabilities: map(),
          client_info: map(),
          timeout: timeout(),
          probe_timeout: timeout(),
          max_pages: pos_integer(),
          cache: boolean(),
          cache_namespace: term(),
          cache_variant: term(),
          input_handlers: input_handlers(),
          max_input_rounds: pos_integer(),
          log_level: Snodo.Logging.level() | nil,
          on_log: (map() -> term()) | nil
        }

  @default_max_input_rounds 10
  @delete_session_timeout 5_000
  @default_probe_timeout 10_000
  @default_max_buffer 100
  @overflow_policies [:drop_oldest, :drop_newest]

  @enforce_keys [:transport, :protocol, :dialect]
  defstruct [
    :transport,
    :protocol,
    :dialect,
    :session,
    dialects: [],
    client_capabilities: %{},
    client_info: %{},
    timeout: 30_000,
    probe_timeout: @default_probe_timeout,
    max_pages: 1_000,
    cache: false,
    cache_namespace: nil,
    cache_variant: nil,
    input_handlers: %{},
    max_input_rounds: @default_max_input_rounds,
    log_level: nil,
    on_log: nil
  ]

  @version Mix.Project.config()[:version]

  # The pause before retrying a result that carries only a requestState, which
  # nothing else slows down. The official TypeScript client paces such a round
  # the same way.
  @state_only_pacing_ms 250

  @list_operations %{
    tools: {"tools/list", "tools"},
    resources: {"resources/list", "resources"},
    resource_templates: {"resources/templates/list", "resourceTemplates"},
    prompts: {"prompts/list", "prompts"}
  }
  @list_kinds Map.keys(@list_operations)
  @log_level_key "io.modelcontextprotocol/logLevel"
  @cacheable_methods [
    "server/discover",
    "tools/list",
    "resources/list",
    "resources/templates/list",
    "prompts/list",
    "resources/read"
  ]

  @doc """
  Builds a client that dispatches to `runtime` in the calling process.

  Options:

    * `:protocol` - a protocol version to speak, or a list of versions to
      allow. Defaults to every version the client speaks: `2026-07-28`,
      `2025-11-25`, and `2025-06-18`. The highest allowed version the runtime
      enables is used; a version the client does not speak, or a choice the
      runtime does not enable, is a -32602 error. An initialize-era version is
      negotiated with `initialize` through the runtime, and the result is in
      the client's `session`.
    * `:client_capabilities` - the capabilities sent with every request, for
      example `%{"elicitation" => %{"form" => %{}}}`. Defaults to `%{}`. The
      capabilities the installed `:input_handlers` imply are added to it.
    * `:input_handlers` - functions that answer the input requests a server
      embeds in an `input_required` result, as a map from request kind to a
      function of one argument. A handler receives the request's `params`
      map and returns `{:ok, response}`, where `response` is the result the
      kind expects, or `{:error, reason}`. The kinds:
        * `:form` and `:url`, the two elicitation modes. `params` carries
          `"mode"`, `"message"`, and `"requestedSchema"` or `"url"`; the
          response is the elicitation result (`"action"` of `"accept"`,
          `"decline"`, or `"cancel"`, with `"content"` for an accepted
          form). Each adds its mode under the `"elicitation"` capability.
        * `:sampling`, the `sampling/createMessage` request SEP-2577
          deprecates. `params` carries `"messages"` and `"maxTokens"` and
          may carry the other `CreateMessageRequestParams` fields; the
          response is a `CreateMessageResult`, checked with
          `Snodo.Sampling.valid_response?/1`. Adds `"sampling" => %{}`; a
          handler that accepts `"tools"` or an `"includeContext"` other
          than `"none"` declares `"tools"` or `"context"` under it in
          `:client_capabilities`.
        * `:roots`, the `roots/list` request SEP-2577 deprecates. `params`
          is `%{}` unless the server sent `"_meta"`; the response is a
          `ListRootsResult`, checked with `Snodo.Roots.valid_response?/1`.
          Adds `"roots" => %{"listChanged" => false}`.
      Defaults to `%{}`, which leaves `input_required` results to the
      caller. See `request/4` for the retry loop.
    * `:max_input_rounds` - the most `input_required` results the client
      answers for one call before failing it. Defaults to 10.
    * `:client_info` - the `Implementation` sent as
      `io.modelcontextprotocol/clientInfo` with every request: a map with
      string `"name"` and `"version"` and, optionally, `"title"`,
      `"description"`, `"websiteUrl"`, and `"icons"`. Defaults to
      `%{"name" => "snodo", "version" => <this library's version>}`.
    * `:auth` - the value handlers and authorization policies read as
      `context.auth`, as a transport would supply it after authenticating.
    * `:max_pages` - the most pages `list_tools/1` and the other list
      functions request before returning an error. Defaults to 1,000.
    * `:cache` - opt in to caching complete discovery, list, and resource-read
      results according to their `ttlMs` and `cacheScope` hints. Defaults to
      `false`. The shared cache holds at most 256 results and 16 MiB.
    * `:log_level` - the lowest `Snodo.Logging` level to ask the server for,
      such as `:info`. On 2026-07-28 it is sent with every request as
      `_meta["io.modelcontextprotocol/logLevel"]`, and a server sends no log
      messages for a request without it. Each request can override it with
      `log_level:`. The initialize-era versions set the level with
      `set_log_level/2` instead. Defaults to `nil`.
    * `:on_log` - a function of one argument, or a pid, to receive the
      server's `notifications/message`. A function is called in the process
      that made the request, with each notification's `params` map
      (`"level"`, `"data"`, and, when the server sent it, `"logger"`), before
      the request returns. A pid is sent `{:snodo_log, params}`. Log messages
      carry no request ID: over HTTP and on a direct client each request
      delivers its own, and over stdio a message goes to one of the requests
      in flight. Defaults to `nil`, which drops them.
  """
  @spec direct(Runtime.t(), keyword()) :: {:ok, t()} | {:error, Error.t()}
  def direct(%Runtime{} = runtime, opts \\ []) when is_list(opts) do
    with {:ok, dialects} <- Handshake.dialects(Keyword.get(opts, :protocol)),
         {:ok, dialect} <- Handshake.enabled(runtime.protocol_registry, dialects) do
      open(Direct, runtime, opts, [dialect])
    end
  end

  @doc """
  Connects to a server in another process or on the network.

  Targets:

    * `{:stdio, command, args}` - runs `command` and speaks newline-delimited
      JSON-RPC over its stdin and stdout. See `Snodo.Client.Stdio` for `:env`,
      `:cd`, `:max_line_bytes`, and `:max_server_requests`. The connection
      closes when the calling process exits.
    * `{:http, url}` - posts each request to a Streamable HTTP endpoint. See
      `Snodo.Client.HTTP` for `:headers`, `:token_provider` (a
      `Snodo.Client.TokenProvider` that supplies and refreshes the bearer
      token), `:ssl`, `:connect_timeout`, `:max_response_bytes`, and connection
      pool limits.
    * `{module, init_arg}` - any `Snodo.Client.Transport`.

  Options for every target:

    * `:protocol` - a protocol version, or a list of versions to allow.
      Defaults to every version the client speaks. See below.
    * `:probe_timeout` - milliseconds to wait for the answer to the
      `server/discover` probe, 10,000 unless set.
    * `:client_capabilities`, `:client_info`, `:max_pages`,
      `:input_handlers`, `:max_input_rounds`, `:cache`, `:log_level`, and
      `:on_log` - as for `direct/2`.
    * `:timeout` - the default request timeout in milliseconds, 30,000 unless
      set. Each request can override it with `timeout:`.

  The version is settled before `connect/2` returns. When the allowed list
  holds both a stateless-era and an initialize-era version, as it does by
  default, the client sends `server/discover` under `:probe_timeout`. A result
  with `supportedVersions` is a 2026-07-28 server's answer, and the highest
  allowed version the server lists is used. Any other answer, whatever the
  error code or the shape, means the server does not speak a stateless
  version: the client closes and reopens the transport, which on stdio starts
  the server again because the probe may already have been processed under
  the older lifecycle rules, and sends `initialize` with the highest allowed
  initialize-era version. A pin, or a list from one era, skips the probe: a
  stateless pin sends nothing at connect time, and an initialize-era pin sends
  `initialize` at once.

  `initialize` carries `:client_capabilities` and `:client_info`. The server's
  `protocolVersion` must be one the client allows, or the client closes the
  connection and returns -32602 with `negotiated` and `requested` in `data`.
  After `notifications/initialized` the client's `session` is a
  `Snodo.Client.Session`; a transport without `notify/3` cannot open such a
  connection. Over HTTP every later request carries `MCP-Protocol-Version`
  and, when the server issued one, `Mcp-Session-Id`, and `close/1` sends a
  `DELETE` for the session. A server that supports none of the allowed
  versions is a -32602 error with `requested` and `supported` in `data`.

  If an initialize-era HTTP request carrying a session ID receives HTTP 404,
  the client returns `{:error, %Snodo.Error{kind: :transport, cause: :session_not_found}}`
  and invalidates the session. Close the old client and call `connect/2` again
  with the same target and options to start a new session. Requests are never
  replayed automatically after session loss.
  """
  @spec connect(target(), keyword()) :: {:ok, t()} | {:error, Error.t()}
  def connect(target, opts \\ [])

  def connect({:stdio, command, args}, opts) when is_binary(command) and is_list(args),
    do: connect({Stdio, {command, args}}, opts)

  def connect({:http, url}, opts) when is_binary(url), do: connect({HTTP, url}, opts)

  def connect({module, init_arg}, opts) when is_atom(module) and is_list(opts) do
    unless Code.ensure_loaded?(module) and function_exported?(module, :request, 3) do
      raise ArgumentError,
            "expected {:stdio, command, args}, {:http, url}, or {transport_module, init_arg}, " <>
              "got a tuple starting with #{inspect(module)}"
    end

    with {:ok, dialects} <- Handshake.dialects(Keyword.get(opts, :protocol)) do
      open(module, init_arg, opts, dialects)
    end
  end

  @doc """
  Closes the client's connection. Closing an in-process client does nothing.

  When the server issued a session id, the transport is told to end the
  session first: over HTTP that is a `DELETE` with `Mcp-Session-Id`. Its
  outcome is not reported, so `close/1` waits for it for at most 5,000 ms,
  or the client's `:timeout` when that is shorter. For a session already known
  to be lost, HTTP closes the connection pool directly.
  """
  @spec close(t()) :: :ok
  def close(%__MODULE__{transport: {module, state}} = client) do
    :ok = end_session(client)
    module.close(state)
  end

  @doc """
  Requests `server/discover`.

  The initialize-era versions do not define it, so on such a connection the
  request is refused with -32601; the server's capabilities and instructions
  are in the client's `session`.
  """
  @spec discover(t(), keyword()) :: response()
  def discover(%__MODULE__{} = client, opts \\ []),
    do: request(client, "server/discover", %{}, opts)

  @doc """
  Requests `ping`, which the initialize-era versions define; the server
  answers with an empty result. 2026-07-28 does not define it, and a server
  of that version answers -32601.
  """
  @spec ping(t()) :: response()
  def ping(%__MODULE__{} = client), do: request(client, "ping")

  @doc """
  Sets the lowest level of log messages the server sends, with
  `logging/setLevel`.

  Only the initialize-era versions define `logging/setLevel`. Over stdio the
  level holds for the connection. Over HTTP it holds for the session when the
  server keeps sessions; a sessionless server applies its own default. On 2026-07-28 the level travels with
  each request instead (the `:log_level` option), and this returns -32601
  without sending anything. Options are those of `request/4`.
  """
  @spec set_log_level(t(), Snodo.Logging.level(), keyword()) :: :ok | {:error, Error.t()}
  def set_log_level(%__MODULE__{} = client, level, opts \\ []) do
    unless Snodo.Logging.parse_level(level) && is_atom(level) do
      raise ArgumentError,
            "expected a level from Snodo.Logging.levels/0, got: #{inspect(level)}"
    end

    if client.dialect.era() == :stateless do
      {:error,
       %Error{
         code: -32_601,
         message: "Protocol #{client.dialect.version()} does not define logging/setLevel",
         kind: :protocol,
         data: %{"method" => "logging/setLevel", "protocolVersion" => client.dialect.version()}
       }}
    else
      case request(client, "logging/setLevel", %{"level" => Atom.to_string(level)}, opts) do
        {:ok, _result} -> :ok
        {:input_required, result} -> {:error, Error.internal("Unexpected input_required", result)}
        {:error, %Error{}} = error -> error
      end
    end
  end

  @doc """
  Lists every tool, following `nextCursor` to the last page.

  The list functions return a -32000 transport error when the server repeats a
  cursor, or when the last of the client's `:max_pages` pages still has a
  `nextCursor`.

  Over HTTP, a tool whose input schema has an invalid `x-mcp-header`
  annotation is left out and a warning is logged, as 2026-07-28 requires.
  """
  @spec list_tools(t(), keyword()) :: {:ok, [map()]} | {:error, Error.t()}
  def list_tools(%__MODULE__{} = client, opts \\ []), do: list_all(client, :tools, opts)

  @doc "Lists every direct resource, following `nextCursor` until the last page."
  @spec list_resources(t(), keyword()) :: {:ok, [map()]} | {:error, Error.t()}
  def list_resources(%__MODULE__{} = client, opts \\ []), do: list_all(client, :resources, opts)

  @doc "Lists every resource template, following `nextCursor` until the last page."
  @spec list_resource_templates(t(), keyword()) :: {:ok, [map()]} | {:error, Error.t()}
  def list_resource_templates(%__MODULE__{} = client, opts \\ []),
    do: list_all(client, :resource_templates, opts)

  @doc "Lists every prompt, following `nextCursor` until the last page."
  @spec list_prompts(t(), keyword()) :: {:ok, [map()]} | {:error, Error.t()}
  def list_prompts(%__MODULE__{} = client, opts \\ []), do: list_all(client, :prompts, opts)

  @doc """
  Requests one page of a list operation.

  `kind` is one of `:tools`, `:resources`, `:resource_templates`, or
  `:prompts`. Pass the previous page's `next_cursor` to continue.
  """
  @spec list_page(t(), list_kind(), String.t() | nil, keyword()) ::
          {:ok, Page.t()} | {:error, Error.t()}
  def list_page(%__MODULE__{} = client, kind, cursor \\ nil, opts \\ [])
      when kind in @list_kinds and (is_binary(cursor) or is_nil(cursor)) do
    {method, key} = Map.fetch!(@list_operations, kind)
    params = if cursor, do: %{"cursor" => cursor}, else: %{}

    case request(client, method, params, opts) do
      {:ok, result} ->
        {:ok,
         %Page{
           items: usable(client, kind, Map.get(result, key, [])),
           next_cursor: Map.get(result, "nextCursor"),
           result: result
         }}

      {:error, %Error{}} = error ->
        error
    end
  end

  @doc """
  Calls a tool, by name or with its definition from `list_tools/1`.

  Options are those of `request/4`. A result with `"isError" => true` is
  returned as `{:ok, result}`: the tool ran and reported its own failure.

  Over HTTP, arguments whose input schema property carries `x-mcp-header`
  are also sent as `Mcp-Param-*` headers, which needs the tool's
  `inputSchema`. Pass the definition map to send them on the first request.
  Called by name, a tool that requires them is refused with -32020; the
  client then lists the tools and retries once with the definition.
  """
  @spec call_tool(t(), String.t() | map(), map(), keyword()) :: response()
  def call_tool(client, tool, arguments \\ %{}, opts \\ [])

  def call_tool(%__MODULE__{} = client, %{"name" => name} = tool, arguments, opts)
      when is_binary(name) and is_map(arguments) do
    request(
      client,
      "tools/call",
      %{"name" => name, "arguments" => arguments},
      Keyword.put(opts, :tool, tool)
    )
  end

  def call_tool(%__MODULE__{} = client, name, arguments, opts)
      when is_binary(name) and is_map(arguments) do
    case request(client, "tools/call", %{"name" => name, "arguments" => arguments}, opts) do
      {:error, %Error{code: -32_020}} = error ->
        retry_with_definition(client, name, arguments, opts, error)

      response ->
        response
    end
  end

  @doc "Reads a resource by exact URI. Options are those of `request/4`."
  @spec read_resource(t(), String.t(), keyword()) :: response()
  def read_resource(%__MODULE__{} = client, uri, opts \\ []) when is_binary(uri) do
    request(client, "resources/read", %{"uri" => uri}, opts)
  end

  @doc "Gets a rendered prompt. Options are those of `request/4`."
  @spec get_prompt(t(), String.t(), map(), keyword()) :: response()
  def get_prompt(%__MODULE__{} = client, name, arguments \\ %{}, opts \\ [])
      when is_binary(name) and is_map(arguments) do
    request(client, "prompts/get", %{"name" => name, "arguments" => arguments}, opts)
  end

  @doc """
  Sends any request method with the given params.

  Use it for methods without a dedicated function, such as
  `completion/complete` or a negotiated extension's methods. The dialect's
  request metadata is merged under `params["_meta"]`; keys already present in
  `params["_meta"]` win.

  Options:

    * `:input_responses` - answers to a previous `{:input_required, result}`,
      keyed by the IDs in its `"inputRequests"`. Sent as `inputResponses`.
    * `:request_state` - the `"requestState"` of a previous
      `{:input_required, result}`. Sent as `requestState`.
    * `:meta` - extra `_meta` entries. These win over the dialect's metadata
      and over `params["_meta"]`.
    * `:trace_context` - a map with a valid W3C `"traceparent"` and optional
      `"tracestate"`. These keys are sent in `_meta` and win over `:meta`.
    * `:progress` - a function of one argument, or a pid, to receive the
      server's progress notifications for this request. The client sends the
      request ID as `_meta.progressToken`; a `"progressToken"` in `:meta` or
      `params["_meta"]` alongside `:progress` raises `ArgumentError`. A
      function is called in the calling process with each notification's
      `params` map (`"progressToken"`, `"progress"`, and, when the server sent
      them, `"total"` and `"message"`) before the request returns. A pid is
      sent `{:snodo_progress, params}`.
    * `:reset_timeout_on_progress` - when `true`, each progress notification
      restarts `:timeout`. Defaults to `false`. Has no effect without
      `:progress`, or on a direct client, which has no timeout.
    * `:max_total_timeout` - with `:reset_timeout_on_progress`, the most
      milliseconds a request may run, counted from when it was sent. Defaults
      to 600,000. A request stopped by this limit returns -32001 with the
      message "Maximum total timeout exceeded" and
      `data: %{"maxTotalTimeoutMs" => limit}`.
    * `:log_level` - overrides the client's `:log_level` for this request.
      `nil` asks for no log messages.
    * `:on_log` - overrides the client's `:on_log` for this request: a
      function of one argument or a pid, called or sent as for the client
      option. `nil` drops the request's log messages.
    * `:timeout` - overrides the client's request timeout.
    * `:extension` - an extension module that owns this request method. Over
      HTTP its `transport_policy/2` supplies routing headers for the exact
      protocol version. On 2025-11-25 this option is required on every
      transport for unlisted methods, as described below.
    * `:argument_schema` - a JSON Schema for `params["arguments"]` on an
      extension request. On HTTP, pass the input schema advertised by the
      server to mirror its `x-mcp-header` arguments. Use with `:extension`.
    * `:answer_input` - when `false`, an `input_required` result is returned
      as `{:input_required, result}` even though the client has
      `:input_handlers`. Defaults to `true`.
    * `:max_input_rounds` - overrides the client's round limit for this
      request.
    * `:bypass_cache` - when `true`, sends an eligible discovery, list, or
      resource-read request even if a cached result is available, and does not
      store its response. Defaults to `false`.

  With `:input_handlers` installed, an `input_required` result is answered
  in the calling process. Every entry of `"inputRequests"` is first matched
  to the handler for its kind and checked for the `params` that kind
  documents; only when all of them pass do the handlers run, one request at
  a time in the sort order of the request IDs (strings, so `"10"` sorts
  before `"2"`). The request is then sent again, on a fresh ID, with the
  responses as `inputResponses` and the result's `"requestState"`
  unchanged. That repeats until the server returns a complete result or
  `:max_input_rounds` results have been answered. A result that carries only
  a `"requestState"` is sent again with it after 250 milliseconds and counts
  as a round. Each round has its own `:timeout`, and `:progress` is delivered
  for every round. The loop stops with an error whose `cause` ends with the
  last `input_required` result, so the caller can finish the flow by hand:

    * -32602 (`kind: :protocol`, `cause: {:no_input_handler, kind, result}`)
      for a request of a kind with no handler; `kind` is the method string
      for a method the client does not know, and `nil` for an entry without
      one. No handler has run.
    * -32603 (`kind: :execution`, `cause: {:input_handler, id, reason, result}`)
      when a handler returned `{:error, reason}`, a value other than
      `{:ok, response}` (`reason` is `{:invalid_return, value}`), or a
      response that is not valid for its kind (`{:invalid_response,
      response}`): an elicitation result without a valid `"action"`, a
      sampling result that is not a `CreateMessageResult`, or a roots
      result that is not a `ListRootsResult`. An exception raised by a
      handler propagates to the caller.
    * -32000 (`kind: :transport`, `data: %{"maxInputRounds" => limit}`,
      `cause: {:max_input_rounds, result}`) at the round limit.
    * -32000 (`kind: :transport`, `cause: result`) for a malformed result: one
      with nothing to answer and no `"requestState"`, or an input request
      whose `params` is not an object or lacks the keys of its kind
      (`"message"` and `"requestedSchema"` for a form, `"message"` and
      `"url"` for a URL, `"messages"` and `"maxTokens"` for sampling; a
      roots request may leave `params` out). No handler has run.

  An unlisted method on 2025-11-25 requires the owning module in `:extension`.
  The module must declare that method for 2025-11-25 and both peers must
  advertise its ID. The server applies the extension's negotiation callback
  before running the route. An unlisted method on 2025-06-18 is refused
  locally with -32601. On 2026-07-28 unlisted methods are sent to the server.
  Methods listed only as server requests or notifications are refused locally
  with -32601.

  `subscriptions/listen` raises `ArgumentError`: its response is a stream,
  which `listen/3` opens.
  """
  @spec request(t(), String.t(), map(), keyword()) :: response()
  def request(%__MODULE__{} = client, method, params \\ %{}, opts \\ [])
      when is_binary(method) and is_map(params) and is_list(opts) do
    if method == "subscriptions/listen" do
      raise ArgumentError, "subscriptions/listen is a stream; open it with Snodo.Client.listen/3"
    end

    bypass_cache = Keyword.get(opts, :bypass_cache, false)

    unless is_boolean(bypass_cache) do
      raise ArgumentError, ":bypass_cache must be a boolean"
    end

    with :ok <- check_method(client, method, opts),
         :ok <- Session.check(client.session) do
      if client.cache and not bypass_cache and cacheable?(method, opts) do
        cached_request(client, method, params, opts)
      else
        send_request(client, method, params, opts, input_plan(client, opts), 0)
      end
    end
  end

  @doc false
  # Sends a notification. The initialize-era handshake sends
  # `notifications/initialized` this way.
  @spec notify(t(), String.t(), map()) :: :ok | {:error, Error.t()}
  def notify(%__MODULE__{transport: {module, state}} = client, method, params)
      when is_binary(method) and is_map(params) do
    message = %{
      "jsonrpc" => "2.0",
      "method" => method,
      "params" => build_params(client, params, [])
    }

    opts = [dialect: client.dialect, timeout: client.timeout] ++ session_options(client)
    module.notify(state, message, opts)
  end

  @doc """
  Opens a `subscriptions/listen` stream and returns its handle.

  `notifications` is the requested filter, sent as `params["notifications"]`
  as given: the core keys `"toolsListChanged"`, `"promptsListChanged"`,
  `"resourcesListChanged"`, and `"resourceSubscriptions"` (a list of URIs),
  and any key a negotiated extension defines, such as the Tasks extension's
  `"taskIds"`. The server validates it and answers -32602 for an invalid one.

  Returns `{:ok, subscription}` once the server's
  `notifications/subscriptions/acknowledged` arrives; `subscription.accepted`
  is the filter the server agreed to, which may be a subset of the request.
  Returns `{:error, %Snodo.Error{}}` for a JSON-RPC error response (for
  example -32601 from a server without a subscription source), for a stream
  the server ends before acknowledging it, and for a transport failure; -32001
  when no acknowledgement arrives within `:timeout`.

  The calling process owns the subscription: events reach it as
  `{:snodo_subscription, ref, payload}` messages once it asks for them with
  `Snodo.Client.Subscription.demand/2`, `next/2`, or `stream/1`, and the
  stream is cancelled when it exits. See `Snodo.Client.Subscription` for the
  payloads and the buffer.

  Options:

    * `:max_buffer` - the most events held for the owner before the overflow
      policy applies. Defaults to 100.
    * `:overflow` - `:drop_oldest` (the default) or `:drop_newest`.
    * `:timeout` - overrides the client's request timeout for the wait for
      the acknowledgement. A direct client has no timeout.
    * `:meta` - extra `_meta` entries, as for `request/4`.
    * `:trace_context` - W3C trace fields, as for `request/4`.

  Raises `ArgumentError` for a custom transport without `listen/3`.
  """
  @spec listen(t(), map(), keyword()) :: {:ok, Subscription.t()} | {:error, Error.t()}
  def listen(%__MODULE__{transport: {module, _state}} = client, notifications, opts \\ [])
      when is_map(notifications) and is_list(opts) do
    unless Code.ensure_loaded?(module) and function_exported?(module, :listen, 3) do
      raise ArgumentError, "#{inspect(module)} does not implement listen/3"
    end

    opts = subscription_options(opts)

    # The initialize-era catalogs do not define subscriptions/listen.
    with :ok <- check_method(client, "subscriptions/listen", []) do
      open_subscription(
        client,
        :listen,
        "subscriptions/listen",
        %{"notifications" => notifications},
        opts,
        []
      )
    end
  end

  @doc false
  @spec open_stream(t(), String.t(), map(), keyword()) ::
          {:ok, Subscription.t()} | {:error, Error.t()}
  def open_stream(%__MODULE__{transport: {module, _state}} = client, method, params, opts)
      when is_binary(method) and is_map(params) and is_list(opts) do
    extension = Keyword.fetch!(opts, :extension)
    decode = Keyword.fetch!(opts, :decode)

    unless is_function(decode, 3) do
      raise ArgumentError, ":decode must be a function of three arguments"
    end

    opts = subscription_options(opts)

    cond do
      client.dialect.era() != :stateless or
          not ExtensionMethod.declared?(extension, client.protocol, method) ->
        undefined_method(client.dialect, method)

      not Code.ensure_loaded?(module) or not function_exported?(module, :open_stream, 3) ->
        {:error,
         Transport.connection_error(
           "The transport does not support extension request streams",
           module
         )}

      true ->
        transport_opts =
          Keyword.take(opts, [:extension, :decode, :argument_schema, :abortable_open])

        open_subscription(client, :open_stream, method, params, opts, transport_opts)
    end
  end

  defp subscription_options(opts) do
    max_buffer = Keyword.get(opts, :max_buffer, @default_max_buffer)
    overflow = Keyword.get(opts, :overflow, :drop_oldest)

    unless is_integer(max_buffer) and max_buffer > 0 do
      raise ArgumentError, ":max_buffer must be a positive integer, got: #{inspect(max_buffer)}"
    end

    unless overflow in @overflow_policies do
      raise ArgumentError,
            ":overflow must be one of #{inspect(@overflow_policies)}, got: #{inspect(overflow)}"
    end

    [max_buffer: max_buffer, overflow: overflow] ++ opts
  end

  defp open_subscription(
         %__MODULE__{transport: {module, state}} = client,
         transport_method,
         method,
         params,
         opts,
         extra
       ) do
    id = System.unique_integer([:positive, :monotonic])
    ref = make_ref()

    raw = %{
      "jsonrpc" => "2.0",
      "id" => id,
      "method" => method,
      "params" => build_params(client, params, opts)
    }

    transport_opts = [
      dialect: client.dialect,
      timeout: Keyword.get(opts, :timeout, client.timeout),
      owner: self(),
      ref: ref,
      max_buffer: Keyword.fetch!(opts, :max_buffer),
      overflow: Keyword.fetch!(opts, :overflow),
      cache_namespace: client.cache_namespace
    ]

    case apply(module, transport_method, [state, raw, transport_opts ++ extra]) do
      {:ok, accepted, pid} when is_map(accepted) and is_pid(pid) ->
        {:ok, %Subscription{ref: ref, id: id, accepted: accepted, owner: self(), pid: pid}}

      {:error, %Error{}} = error ->
        error
    end
  end

  defp send_request(client, method, params, opts, plan, round) do
    id = System.unique_integer([:positive, :monotonic])
    progress = progress_callback(Keyword.get(opts, :progress))

    raw = %{
      "jsonrpc" => "2.0",
      "id" => id,
      "method" => method,
      "params" => client |> build_params(params, opts) |> put_progress_token(progress, id)
    }

    {module, state} = client.transport

    transport_opts =
      [dialect: client.dialect, timeout: Keyword.get(opts, :timeout, client.timeout)] ++
        Keyword.take(opts, [
          :tool,
          :on_response_headers,
          :extension,
          :argument_schema,
          :on_cache_credential,
          :cache_token
        ]) ++
        session_options(client) ++
        progress_options(progress, opts) ++ log_options(client, opts)

    case module.request(state, raw, transport_opts) do
      {:ok, response} ->
        response
        |> Response.decode()
        |> answer_input(client, method, params, opts, plan, round)

      {:error, %Error{code: -32_022} = error} ->
        renegotiate(client, method, params, opts, plan, round, error)

      {:error, %Error{}} = error ->
        error
    end
  end

  # A server that dropped the connection's version refuses the request with
  # -32022 before running it (the version is validated in the dialect's request
  # validation, ahead of dispatch), so one resend under another allowed version
  # from its `supported` list is safe. The renegotiated client lives for this
  # request only; a session it opened is ended afterwards. A handshake request,
  # a version the client does not allow, and a client that already holds an
  # initialize-era session (a second `initialize` on its connection would break
  # the lifecycle) surface the error as it came; a second refusal surfaces the
  # error from the resent request. The `server/discover` and `initialize`
  # method guard is what keeps the connect-time handshake from renegotiating.
  # The handshake runs with `keep_open`, so a failure leaves the caller's
  # connection open. The transport is not reopened (the reopen function is a stub): the refusing
  # server is stateless and kept nothing from the refused request, the same
  # situation as `initialize` after a successful `server/discover` in `settle/3`.
  defp renegotiate(client, method, params, opts, plan, round, error) do
    with false <- Keyword.get(opts, :renegotiated, false),
         false <- method in ["initialize", "server/discover"],
         :stateless <- client.dialect.era(),
         supported when is_list(supported) <- get_in_data(error, "supported"),
         dialect when not is_nil(dialect) <-
           Enum.find(client.dialects, &(&1 != client.dialect and &1.version() in supported)),
         {:ok, renegotiated} <-
           Handshake.run(%{client | session: nil}, [dialect], fn -> {:error, error} end,
             probe_timeout: client.probe_timeout,
             keep_open: true
           ) do
      try do
        with :ok <- check_method(renegotiated, method, opts) do
          send_request(
            renegotiated,
            method,
            params,
            Keyword.put(opts, :renegotiated, true),
            plan,
            round
          )
        end
      after
        end_session(renegotiated)
      end
    else
      # A refused `initialize` leaves the original error as the more useful one;
      # any other handshake failure (transport, crash) is the real cause.
      {:error, %Error{code: code} = failure} when code not in [-32_602, -32_022] ->
        {:error, failure}

      _not_renegotiated ->
        {:error, error}
    end
  end

  defp get_in_data(%Error{data: %{} = data}, key), do: Map.get(data, key)
  defp get_in_data(%Error{}, _key), do: nil

  defp end_session(%__MODULE__{transport: {module, state}, session: %Session{id: id}} = client)
       when is_binary(id) do
    if function_exported?(module, :delete_session, 2) and not Session.lost?(client.session) do
      opts = [
        headers: session_headers(client),
        timeout: min(client.timeout, @delete_session_timeout)
      ]

      :ok = module.delete_session(state, opts ++ http_session(client))
    end

    :ok
  end

  defp end_session(_client), do: :ok

  # `plan` is nil when the client has no handlers or the call opted out; the
  # result then reaches the caller as it is.
  defp answer_input({:input_required, result}, client, method, params, opts, %{} = plan, round) do
    with :ok <- check_rounds(plan, round, result),
         {:ok, responses} <- Input.answer(plan.handlers, result) do
      if map_size(responses) == 0, do: Process.sleep(@state_only_pacing_ms)
      if on_round = Keyword.get(opts, :on_input_round), do: on_round.()

      opts =
        opts
        |> Keyword.drop([:input_responses, :request_state, :cache_token])
        |> put_present_option(:input_responses, responses)
        |> put_present_option(:request_state, Map.get(result, "requestState"))

      send_request(client, method, params, opts, plan, round + 1)
    end
  end

  defp answer_input(
         {:error, %Error{code: -32_022} = error},
         client,
         method,
         params,
         opts,
         plan,
         round
       ),
       do: renegotiate(client, method, params, opts, plan, round, error)

  defp answer_input(response, _client, _method, _params, _opts, _plan, _round), do: response

  defp check_rounds(%{max_rounds: limit}, round, _result) when round < limit, do: :ok

  defp check_rounds(%{max_rounds: limit}, _round, result),
    do: {:error, Input.rounds_exceeded(limit, result)}

  defp input_plan(%__MODULE__{} = client, opts) do
    answer? = Keyword.get(opts, :answer_input, true)
    max_rounds = max_input_rounds!(Keyword.get(opts, :max_input_rounds, client.max_input_rounds))

    unless is_boolean(answer?) do
      raise ArgumentError, ":answer_input must be a boolean, got: #{inspect(answer?)}"
    end

    if answer? and map_size(client.input_handlers) > 0,
      do: %{handlers: client.input_handlers, max_rounds: max_rounds},
      else: nil
  end

  defp max_input_rounds!(rounds) when is_integer(rounds) and rounds > 0, do: rounds

  defp max_input_rounds!(rounds) do
    raise ArgumentError, ":max_input_rounds must be a positive integer, got: #{inspect(rounds)}"
  end

  defp put_present_option(opts, _key, nil), do: opts
  defp put_present_option(opts, _key, empty) when empty == %{}, do: opts
  defp put_present_option(opts, key, value), do: Keyword.put(opts, key, value)

  defp open(module, init_arg, opts, [first | _others] = dialects) do
    settings = settings!(opts)

    settings =
      if settings.cache,
        do: Map.put(settings, :cache_namespace, cache_namespace(module, init_arg)),
        else: settings

    handlers = settings.input_handlers

    # A transport whose connection outlives one request (stdio) answers the
    # server's requests through the same handlers as the client itself.
    connect_opts = Keyword.put(opts, :on_server_request, &Input.answer_request(handlers, &1))
    reopen = fn -> module.connect(init_arg, connect_opts) end

    with {:ok, state} <- reopen.() do
      client =
        struct!(
          __MODULE__,
          Map.merge(settings, %{
            transport: {module, state},
            protocol: first.version(),
            dialect: first,
            dialects: dialects,
            cache_variant: cache_variant(module, state)
          })
        )

      Handshake.run(client, dialects, reopen, probe_timeout: settings.probe_timeout)
    end
  end

  # The options every client takes, validated before anything connects.
  defp settings!(opts) do
    capabilities = Keyword.get(opts, :client_capabilities, %{})
    max_pages = Keyword.get(opts, :max_pages, 1_000)
    cache = Keyword.get(opts, :cache, false)
    handlers = opts |> Keyword.get(:input_handlers, %{}) |> Input.validate_handlers!()

    max_input_rounds =
      max_input_rounds!(Keyword.get(opts, :max_input_rounds, @default_max_input_rounds))

    unless is_map(capabilities) do
      raise ArgumentError, ":client_capabilities must be a map, got: #{inspect(capabilities)}"
    end

    unless is_integer(max_pages) and max_pages > 0 do
      raise ArgumentError, ":max_pages must be a positive integer, got: #{inspect(max_pages)}"
    end

    unless is_boolean(cache) do
      raise ArgumentError, ":cache must be a boolean, got: #{inspect(cache)}"
    end

    client_info = Keyword.get_lazy(opts, :client_info, &default_client_info/0)
    validate_client_info!(client_info)
    log_level = log_level!(Keyword.get(opts, :log_level))
    on_log = log_callback(Keyword.get(opts, :on_log))

    %{
      client_capabilities: Input.merge_capabilities(Input.capabilities(handlers), capabilities),
      client_info: client_info,
      timeout: timeout!(:timeout, Keyword.get(opts, :timeout, 30_000)),
      probe_timeout:
        timeout!(:probe_timeout, Keyword.get(opts, :probe_timeout, @default_probe_timeout)),
      max_pages: max_pages,
      cache: cache,
      input_handlers: handlers,
      max_input_rounds: max_input_rounds,
      log_level: log_level,
      on_log: on_log
    }
  end

  defp timeout!(_option, :infinity), do: :infinity
  defp timeout!(_option, timeout) when is_integer(timeout) and timeout > 0, do: timeout

  defp timeout!(option, timeout) do
    raise ArgumentError,
          "#{inspect(option)} must be a positive integer or :infinity, got: #{inspect(timeout)}"
  end

  defp check_method(%__MODULE__{dialect: dialect} = client, method, opts) do
    cond do
      defined?(dialect, method) ->
        :ok

      listed?(dialect, method) ->
        undefined_method(dialect, method)

      dialect.era() == :stateless ->
        :ok

      true ->
        check_extension_method(client, method, Keyword.get(opts, :extension))
    end
  end

  defp check_extension_method(
         %__MODULE__{session: %Session{version: "2025-11-25"} = session} = client,
         method,
         extension
       ) do
    with true <- ExtensionMethod.declared?(extension, session.version, method),
         id when is_binary(id) <- extension_id(extension) do
      cond do
        function_exported?(extension, :initialize_capability_name, 0) ->
          check_initialize_capability(client, session, extension, method)

        not advertises_extension?(session.server_capabilities, id) ->
          undefined_method(client.dialect, method, "Server did not advertise extension #{id}")

        not advertises_extension?(client.client_capabilities, id) ->
          undefined_method(client.dialect, method, "Client did not advertise extension #{id}")

        true ->
          :ok
      end
    else
      _unknown -> undefined_method(client.dialect, method)
    end
  end

  defp check_extension_method(client, method, _extension),
    do: undefined_method(client.dialect, method)

  defp check_initialize_capability(client, session, extension, method) do
    name = extension.initialize_capability_name()

    if is_map(Map.get(session.server_capabilities, name)),
      do: :ok,
      else: undefined_method(client.dialect, method, "Server did not advertise #{name}")
  end

  defp extension_id(extension) do
    if function_exported?(extension, :id, 0), do: extension.id()
  rescue
    _error -> nil
  catch
    _kind, _reason -> nil
  end

  defp advertises_extension?(%{"extensions" => extensions}, id) when is_map(extensions),
    do: is_map(Map.get(extensions, id))

  defp advertises_extension?(_capabilities, _id), do: false

  defp undefined_method(dialect, method, message \\ nil) do
    {:error,
     %Error{
       code: -32_601,
       message: message || "Protocol #{dialect.version()} does not define #{method}",
       kind: :protocol,
       data: %{"method" => method, "protocolVersion" => dialect.version()}
     }}
  end

  defp defined?(dialect, method) do
    match?(
      {:ok, %Profile.Method{kind: :request, status: :implemented}},
      Profile.fetch_method(dialect.profile(), method, :client_to_server)
    )
  end

  defp listed?(dialect, method), do: Profile.fetch_method(dialect.profile(), method) != :error

  # Once a session exists, every message carries its headers and the server's
  # own requests are answered. Before that, on a stateless connection, only a
  # client with handlers has anything to answer them with.
  defp session_options(%__MODULE__{session: %Session{} = session} = client) do
    opts =
      [headers: session_headers(client), on_server_request: responder(client)] ++
        http_session(client)

    case {client.transport, session.version} do
      {{Direct, _state}, "2025-11-25"} ->
        Keyword.put(
          opts,
          :session,
          Direct.session_snapshot(client.client_info, client.client_capabilities)
        )

      _other ->
        opts
    end
  end

  defp session_options(%__MODULE__{input_handlers: handlers}) when handlers == %{}, do: []
  defp session_options(%__MODULE__{} = client), do: [on_server_request: responder(client)]

  defp http_session(%__MODULE__{transport: {HTTP, _state}, session: session}),
    do: [session: session]

  defp http_session(_client), do: []

  defp session_headers(%__MODULE__{session: %Session{version: version, id: id}}) do
    [{"mcp-protocol-version", version}] ++ if(id, do: [{"mcp-session-id", id}], else: [])
  end

  defp responder(%__MODULE__{input_handlers: handlers}), do: &Input.answer_request(handlers, &1)

  defp default_client_info, do: %{"name" => "snodo", "version" => @version}

  defp validate_client_info!(%{"name" => name, "version" => version} = info)
       when is_binary(name) and name != "" and is_binary(version) do
    unless Enum.all?(Map.keys(info), &is_binary/1) do
      raise ArgumentError, ":client_info must have string keys, got: #{inspect(info)}"
    end
  end

  defp validate_client_info!(info) do
    raise ArgumentError,
          ":client_info must be a map with string \"name\" and \"version\", got: #{inspect(info)}"
  end

  defp build_params(client, params, opts) do
    metadata =
      client.dialect.request_metadata(client.client_capabilities)
      |> put_client_info(client)
      |> Map.merge(Map.get(params, "_meta", %{}))
      |> put_log_level(client, Keyword.get(opts, :log_level, client.log_level))
      |> Map.merge(Keyword.get(opts, :meta, %{}))
      |> Map.merge(trace_context_metadata!(opts))

    params
    |> put_present("inputResponses", Keyword.get(opts, :input_responses))
    |> put_present("requestState", Keyword.get(opts, :request_state))
    |> put_metadata(metadata)
  end

  # The initialize-era dialects have no request metadata, so an empty `_meta`
  # is left out rather than sent as an empty object.
  defp put_metadata(params, metadata) when metadata == %{}, do: Map.delete(params, "_meta")
  defp put_metadata(params, metadata), do: Map.put(params, "_meta", metadata)

  defp trace_context_metadata!(opts) do
    case Keyword.fetch(opts, :trace_context) do
      {:ok, value} -> TraceContext.client_metadata!(value)
      :error -> %{}
    end
  end

  # Only stateless dialects carry client info on every request.
  defp put_client_info(metadata, %__MODULE__{dialect: dialect, client_info: info}) do
    if function_exported?(dialect, :client_info_key, 0),
      do: Map.put(metadata, dialect.client_info_key(), info),
      else: metadata
  end

  # Only the stateless dialects carry the level on each request.
  defp put_log_level(metadata, _client, nil), do: metadata

  defp put_log_level(metadata, %__MODULE__{dialect: dialect}, level) do
    level = log_level!(level)

    if dialect.era() == :stateless,
      do: Map.put(metadata, @log_level_key, Atom.to_string(level)),
      else: metadata
  end

  defp log_level!(nil), do: nil

  defp log_level!(level) when is_atom(level) do
    if Snodo.Logging.parse_level(level),
      do: level,
      else: raise(ArgumentError, ":log_level must be one of Snodo.Logging.levels/0 or nil")
  end

  defp log_level!(_level),
    do: raise(ArgumentError, ":log_level must be one of Snodo.Logging.levels/0 or nil")

  defp log_callback(nil), do: nil
  defp log_callback(pid) when is_pid(pid), do: &send(pid, {:snodo_log, &1})
  defp log_callback(fun) when is_function(fun, 1), do: fun

  defp log_callback(other) do
    raise ArgumentError,
          ":on_log must be a function of one argument or a pid, got: #{inspect(other)}"
  end

  # A request's own `:on_log`, even nil, replaces the client's.
  defp log_options(%__MODULE__{on_log: on_log}, opts) do
    on_log =
      if Keyword.has_key?(opts, :on_log),
        do: log_callback(Keyword.fetch!(opts, :on_log)),
        else: on_log

    if on_log, do: [on_log: on_log], else: []
  end

  defp progress_callback(nil), do: nil
  defp progress_callback(pid) when is_pid(pid), do: &send(pid, {:snodo_progress, &1})
  defp progress_callback(fun) when is_function(fun, 1), do: fun

  defp progress_callback(other) do
    raise ArgumentError,
          ":progress must be a function of one argument or a pid, got: #{inspect(other)}"
  end

  defp put_progress_token(params, nil, _id), do: params

  defp put_progress_token(params, _progress, id) do
    metadata = Map.get(params, "_meta", %{})

    if Map.has_key?(metadata, "progressToken") do
      raise ArgumentError,
            ":progress sets the progressToken; do not also pass one in :meta or params"
    end

    Map.put(params, "_meta", Map.put(metadata, "progressToken", id))
  end

  defp progress_options(nil, _opts), do: []

  defp progress_options(progress, opts) do
    reset? = Keyword.get(opts, :reset_timeout_on_progress, false)
    max_total = Keyword.get(opts, :max_total_timeout, Deadline.default_max_total_timeout())

    unless is_boolean(reset?) do
      raise ArgumentError, ":reset_timeout_on_progress must be a boolean, got: #{inspect(reset?)}"
    end

    unless is_integer(max_total) and max_total > 0 do
      raise ArgumentError,
            ":max_total_timeout must be a positive integer, got: #{inspect(max_total)}"
    end

    [on_progress: progress, reset_timeout_on_progress: reset?, max_total_timeout: max_total]
  end

  defp put_present(params, _key, nil), do: params
  defp put_present(params, key, value), do: Map.put(params, key, value)

  defp retry_with_definition(
         %__MODULE__{transport: {HTTP, _state}} = client,
         name,
         arguments,
         opts,
         error
       ) do
    with {:ok, tools} <- list_tools(client),
         %{"inputSchema" => schema} = tool <- Enum.find(tools, &(&1["name"] == name)),
         {:ok, [_annotation | _others]} <- ParamHeaders.annotations(schema) do
      call_tool(client, tool, arguments, opts)
    else
      _no_headers_to_add -> error
    end
  end

  defp retry_with_definition(_client, _name, _arguments, _opts, error), do: error

  # Only Streamable HTTP mirrors `x-mcp-header` arguments, so only there does an
  # invalid annotation make a tool unusable.
  defp usable(%__MODULE__{transport: {HTTP, _state}}, :tools, tools) do
    Enum.filter(tools, fn tool ->
      case ParamHeaders.annotations(Map.get(tool, "inputSchema", %{})) do
        {:ok, _annotations} ->
          true

        {:error, reason} ->
          Logger.warning("Ignoring tool #{inspect(tool["name"])}: #{reason}")
          false
      end
    end)
  end

  defp usable(_client, _kind, items), do: items

  defp list_all(client, kind, opts), do: collect_pages(client, kind, nil, %{}, [], opts)

  # A remote server can hand back a cursor it already issued, or a new cursor
  # on every page; following either would never terminate. `seen` holds the
  # cursor of every page after the first.
  defp collect_pages(client, kind, cursor, seen, pages, opts) do
    with {:ok, %Page{items: items, next_cursor: next}} <- list_page(client, kind, cursor, opts) do
      pages = [items | pages]

      cond do
        is_nil(next) ->
          {:ok, pages |> Enum.reverse() |> Enum.concat()}

        Map.has_key?(seen, next) ->
          {:error,
           Transport.connection_error("The server repeated a pagination cursor", %{
             kind: kind,
             cursor: next
           })}

        map_size(seen) + 1 >= client.max_pages ->
          {:error,
           Transport.connection_error(
             "The server sent more than #{client.max_pages} pages",
             %{kind: kind, max_pages: client.max_pages}
           )}

        true ->
          collect_pages(client, kind, next, Map.put(seen, next, true), pages, opts)
      end
    end
  end

  defp cacheable?(method, opts),
    do: method in @cacheable_methods and Keyword.keys(opts) -- [:bypass_cache, :timeout] == []

  defp cached_request(client, method, params, opts) do
    base =
      {client.cache_namespace, client.protocol, client.cache_variant, client.client_capabilities,
       client.client_info, method, params}

    case Cache.lookup_public(base) do
      {:hit, result} ->
        {:ok, result}

      {:miss, generation} ->
        cached_private_request(client, base, method, params, opts, generation)
    end
  end

  defp cached_private_request(client, base, method, params, opts, generation) do
    case cache_credential(client) do
      {:ok, credential, token} ->
        case Cache.lookup_private(base, credential) do
          {:hit, result} ->
            {:ok, result}

          {:miss, generation} ->
            fetch_and_cache(client, base, method, params, opts, credential, token, generation)
        end

      {:error, %Error{}} = error ->
        error

      :unknown ->
        fetch_and_cache(client, base, method, params, opts, nil, nil, generation)
    end
  end

  defp fetch_and_cache(client, base, method, params, opts, credential, token, generation) do
    ref = make_ref()

    report = fn actual ->
      Process.put(ref, {actual, client.session && client.session.id})
    end

    # A result reached by answering input requests depends on those answers,
    # so it is not cached under the original request.
    input_round = make_ref()

    {outcome, actual, answered?} =
      try do
        request_opts =
          opts
          |> Keyword.put(:on_cache_credential, report)
          |> Keyword.put(:cache_token, token)
          |> Keyword.put(:on_input_round, fn -> Process.put(input_round, true) end)

        outcome = send_request(client, method, params, request_opts, input_plan(client, opts), 0)
        {outcome, Process.get(ref, credential), Process.get(input_round, false)}
      after
        Process.delete(ref)
        Process.delete(input_round)
      end

    unless answered? do
      maybe_cache(outcome, base, if(is_nil(credential), do: nil, else: actual), generation)
    end

    outcome
  end

  defp maybe_cache({:ok, %{} = result}, base, actual, generation),
    do: Cache.put(base, actual, generation, result)

  defp maybe_cache(_outcome, _base, _actual, _generation), do: :ok

  defp cache_namespace(HTTP, url), do: {:http, url}

  defp cache_namespace(Direct, runtime),
    do: {:direct, :crypto.hash(:sha256, :erlang.term_to_binary(runtime))}

  defp cache_namespace(_module, _init_arg), do: {:client, make_ref()}

  defp cache_variant(HTTP, state), do: HTTP.cache_variant(state)
  defp cache_variant(_module, _state), do: nil

  defp cache_credential(%__MODULE__{transport: {HTTP, state}, session: session}) do
    with {:ok, credential, token} <- HTTP.cache_credential(state) do
      {:ok, {credential, session && session.id}, token}
    end
  end

  defp cache_credential(%__MODULE__{transport: {Direct, state}, session: session}) do
    {:ok, {:crypto.hash(:sha256, :erlang.term_to_binary(state.auth)), session && session.id}, nil}
  end

  defp cache_credential(%__MODULE__{}), do: :unknown
end
