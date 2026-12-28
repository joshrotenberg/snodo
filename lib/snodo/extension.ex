defmodule Snodo.Extension do
  @moduledoc """
  Behaviour for explicitly installed, exact-versioned out-of-tree extensions.

  When the server is started without `:capabilities`, installed modules are
  advertised and their hooks become active where the protocol supports them.
  The optional `server_settings/1` callback receives the installed keyword
  list or map of options (`[]` for a bare module) and returns a JSON object
  sent to clients in discovery or a 2025-11-25 `initialize` result. The default
  settings are `%{}`.

  An extension for exactly 2025-11-25 can implement
  `initialize_capability_name/0` to project its `server_settings/1` to the named
  top-level capability on an initialize-era session. The runtime enables the
  module by extension ID, including in an explicit `:capabilities` map. Its
  routes must opt into accepting a client without an extension declaration.

  An explicit `:capabilities` map supplies negotiated extension settings.
  The top-level initialize projection uses settings from the module. To keep a module installed but inert, omit
  its ID from that map's `"extensions"` entries.

  Extension-owned routes cover top-level client-to-server requests. A
  `Snodo.Extension.Method` can opt into `client_capability: :optional` to
  accept an omitted client declaration when the server advertises the
  extension. `Snodo.Context.extensions` records the result of successful
  negotiation.

  An MCP 2025-11-25 initialize-capability adapter can return `"task"` from
  `initialize_tool_parameter/1` to own that `tools/call` parameter. Return
  `nil` to leave task-augmented calls disabled. The owner can contribute
  fields to visible legacy tool definitions with
  `initialize_tool_fields/2`. An augmented call runs through the usual
  middleware. A wire result from that call is validated and shaped by its
  owner through `shape_initialize_tool_result/2`.

  An optional `around_dispatch/4` callback can wrap core
  protocol execution for an advertised, exact-version-compatible extension.
  Its continuation accepts a request context, allowing middleware to pass a
  derived immutable context to the next extension and ultimately the core
  handler. Middleware also runs before peer negotiation succeeds, and can
  inspect `Snodo.Context.extensions` to distinguish negotiated requests.

  For methods that require a client declaration, `missing_capability_error/2`
  can customize the error when the server advertised the extension and the
  client omitted it. The default is method not found.

  An optional `transport_policy/2` callback can adapt the selected protocol's
  transport policy for an extension-owned route. The callback is considered
  only for an exact-version-compatible route advertised by the server.

  A stateless extension route can open a stream with
  `Snodo.Subscription.open_request/3` and return `Snodo.Result.subscription/1`
  from `dispatch/3`. The transport owns delivery, bounded pulling, and cleanup.
  Select `stream_mode: :sse` in the HTTP transport policy for the route.

  Extensions may optionally contribute fields to `subscriptions/listen` with
  `subscription_filter/2` and shape matching source events with
  `shape_subscription_event/3`. The framework invokes these callbacks only for
  an installed, advertised, exact-version-compatible extension and retains
  per-extension filter ownership through the stream lifecycle.
  Implement `validate_subscription_settings!/2` to validate advertised
  subscription settings at runtime construction. Its arguments are the
  settings and whether a subscription source is configured. Initialize
  adapters validate both their runtime capability entry and projected
  settings when they differ. Return `:ok` or raise `ArgumentError`.

  An extension whose `around_dispatch/4` answers `tools/call` for tools that
  are not in the router, as `Snodo.Proxy` does, can implement
  `tool_input_schema/2`. Streamable HTTP calls it when the router has no tool
  of the called name, so it can check the tool's `Mcp-Param-*` headers. It
  receives the tool name and the extension's installed options, and returns
  the tool's input schema with the `Snodo.Authorization` policy that decides
  whether a caller may see the tool, or `:error` for a tool it does not serve.
  A header failure for a tool that policy conceals is answered like an unknown
  tool.

  Middleware that defers or persists a call instead of passing it to the
  continuation must first call `check_dispatch/3`, so the deferred work passes
  the same lookup, authorization, and argument checks as a direct call.

  Other outbound methods and MRTR-embedded operations require additional
  routing infrastructure and cannot be advertised as extension-owned routes
  through this behaviour yet.
  """

  alias Snodo.Context
  alias Snodo.Error
  alias Snodo.Extension.Method
  alias Snodo.Result
  alias Snodo.Transport.Policy

  @type dispatch_result :: {:ok, Result.t()} | {:error, Error.t()}
  @type continuation :: (Context.t() -> dispatch_result())

  @callback id() :: String.t()
  @callback server_settings(options :: keyword() | map()) :: map()
  @callback initialize_capability_name() :: String.t()
  @callback initialize_tool_parameter(settings :: map()) :: String.t() | nil
  @callback initialize_tool_fields(name :: String.t(), options :: keyword() | map()) :: map()
  @callback shape_initialize_tool_result(Result.t(), Context.t()) ::
              {:ok, map()} | {:error, Error.t()}
  @callback methods() :: [Method.t()]
  @callback negotiate(client_settings :: map(), server_settings :: map()) ::
              {:ok, map()} | :not_negotiated | {:error, Error.t()}
  @callback validate_operation(operation :: term(), params :: map(), Context.t()) ::
              :ok | {:error, Error.t()}
  @callback dispatch(operation :: term(), params :: map(), Context.t()) ::
              dispatch_result()
  @callback shape_result(operation :: term(), Result.t(), Context.t()) :: map()
  @callback shape_error(Error.t(), Context.t()) :: map()
  @callback around_dispatch(
              operation :: term(),
              params :: map(),
              Context.t(),
              continuation()
            ) :: dispatch_result()
  @callback missing_capability_error(method :: String.t(), Context.t()) ::
              Error.t() | :method_not_found
  @callback transport_policy(Snodo.Envelope.t(), Policy.t()) :: Policy.t()
  @callback validate_subscription_settings!(
              server_settings :: map(),
              source_configured? :: boolean()
            ) ::
              :ok
  @callback subscription_filter(requested_filter :: map(), Context.t()) ::
              {:ok, accepted_filter :: map()} | {:error, Error.t()}
  # On initialize-era sessions this contributes fields to the server-created
  # filter. The ordinary filter and shaping callbacks still own those fields.
  @callback session_subscription_filter(Context.t()) :: {:ok, map()} | {:error, Error.t()}
  @callback shape_subscription_event(
              Snodo.Subscription.Event.t(),
              Snodo.Envelope.id(),
              Context.t()
            ) :: map() | :drop

  @callback tool_input_schema(name :: String.t(), options :: keyword() | map()) ::
              {:ok, input_schema :: map(), Snodo.Authorization.config()} | :error

  @optional_callbacks server_settings: 1,
                      initialize_capability_name: 0,
                      initialize_tool_parameter: 1,
                      initialize_tool_fields: 2,
                      shape_initialize_tool_result: 2,
                      around_dispatch: 4,
                      missing_capability_error: 2,
                      transport_policy: 2,
                      validate_subscription_settings!: 2,
                      subscription_filter: 2,
                      session_subscription_filter: 1,
                      shape_subscription_event: 3,
                      tool_input_schema: 2

  @doc """
  Runs the core checks for `operation` without running it, from inside
  `around_dispatch/4`: the component lookup, the authorization policy's
  `:invocation` phase, and argument validation (see `Snodo.Router.check/5`).
  Only `{:tools_call, name}` is supported.

  Returns `:ok` when the call would run. Otherwise it returns what the direct
  call would: `{:ok, result}` with a tool error result for missing or invalid
  arguments, or `{:error, error}`. Outside middleware run by `Snodo.Server`
  there is no check to run, and it returns an error.
  """
  @spec check_dispatch(term(), map(), Context.t()) ::
          :ok | {:ok, Result.t()} | {:error, Error.t()}
  def check_dispatch(operation, params, %Context{dispatch_check: check} = context)
      when is_function(check, 3) and is_map(params),
      do: check.(operation, params, context)

  def check_dispatch(_operation, _params, %Context{}),
    do: {:error, Error.internal("Dispatch checks are only available to server middleware")}
end
