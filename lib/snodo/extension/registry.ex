defmodule Snodo.Extension.Registry do
  @moduledoc """
  Immutable registry for explicitly installed extension modules.

  Registration rejects collisions against the complete core catalog for an
  exact protocol revision, including unsupported and MRTR-only method names.
  Installation, advertisement, and peer negotiation are separate. Extension
  routes require negotiation by default. A method can accept an omitted
  client declaration when the server advertises the extension. Advertised
  compatible middleware can enforce policy before core execution.
  """

  alias Snodo.Context
  alias Snodo.Envelope
  alias Snodo.Error
  alias Snodo.Extension.Method
  alias Snodo.Extension.Route
  alias Snodo.JSONValue
  alias Snodo.Protocol.Inspector
  alias Snodo.Protocol.Registry, as: ProtocolRegistry
  alias Snodo.Result
  alias Snodo.Subscription.Event, as: SubscriptionEvent
  alias Snodo.Subscription.Filter, as: SubscriptionFilter
  alias Snodo.Transport.Policy

  @required_callbacks [
    id: 0,
    methods: 0,
    negotiate: 2,
    validate_operation: 3,
    dispatch: 3,
    shape_result: 3,
    shape_error: 2
  ]

  @initialize_core_capabilities ~w(tools prompts resources completions logging experimental extensions)
  @extension_id ~r/^(?:(?:[A-Za-z](?:[A-Za-z0-9-]*[A-Za-z0-9])?)(?:\.(?:[A-Za-z](?:[A-Za-z0-9-]*[A-Za-z0-9])?))*\/)(?:[A-Za-z0-9](?:[A-Za-z0-9._-]*[A-Za-z0-9])?)$/

  @type extension_options :: keyword() | map()
  @type entry ::
          module() | {module(), extension_options()} | {:declared, String.t(), map()}
  @type dispatch_result :: {:ok, Result.t()} | {:error, Error.t()}
  @type continuation :: (Context.t() -> dispatch_result())

  @type t :: %__MODULE__{
          by_id: %{optional(String.t()) => module()},
          routes: %{optional({String.t(), String.t()}) => Route.t()},
          versions_by_id: %{optional(String.t()) => MapSet.t(String.t())},
          options_by_id: %{optional(String.t()) => extension_options()},
          initialize_capabilities: %{
            optional(String.t()) => %{
              name: String.t(),
              settings: map(),
              tool_parameter: String.t() | nil
            }
          },
          ordered_ids: [String.t()]
        }

  @enforce_keys [
    :by_id,
    :routes,
    :versions_by_id,
    :options_by_id,
    :initialize_capabilities,
    :ordered_ids
  ]
  defstruct @enforce_keys

  @doc false
  @spec new([entry()], ProtocolRegistry.t()) :: t()
  def new(extensions, %ProtocolRegistry{} = protocol_registry) when is_list(extensions) do
    Enum.reduce(extensions, empty(), fn entry, registry ->
      register(registry, entry, protocol_registry)
    end)
  end

  @doc false
  @spec empty() :: t()
  def empty do
    %__MODULE__{
      by_id: %{},
      routes: %{},
      versions_by_id: %{},
      options_by_id: %{},
      initialize_capabilities: %{},
      ordered_ids: []
    }
  end

  @doc "Adds application-owned options for installed extensions compatible with the context."
  @spec put_options(t(), Context.t()) :: Context.t()
  def put_options(%__MODULE__{} = registry, %Context{} = context) do
    options =
      registry
      |> compatible_ids(context.protocol_version)
      |> Map.new(fn id -> {id, Map.fetch!(registry.options_by_id, id)} end)

    %{context | extension_options: options}
  end

  @doc false
  @spec default_advertisement(t()) :: %{optional(String.t()) => map()}
  def default_advertisement(%__MODULE__{} = registry) do
    Map.new(registry.ordered_ids, fn id ->
      {id, default_settings(registry, id)}
    end)
  end

  defp default_settings(registry, id) do
    case registry.initialize_capabilities do
      %{^id => %{settings: settings}} ->
        settings

      _other ->
        module = Map.fetch!(registry.by_id, id)
        options = Map.fetch!(registry.options_by_id, id)
        server_settings(module, options)
    end
  end

  defp server_settings(Snodo.Extension.Declared, settings), do: settings

  defp server_settings(module, options) do
    if function_exported?(module, :server_settings, 1) do
      settings = module.server_settings(options)

      unless is_map(settings) and not is_struct(settings) and JSONValue.valid?(settings) do
        raise ArgumentError,
              "extension #{inspect(module)} server_settings/1 must return a JSON object, " <>
                "got: #{inspect(settings)}"
      end

      settings
    else
      %{}
    end
  end

  @doc false
  # The server settings of declared extensions, keyed by id, for the runtime
  # to advertise.
  @spec declared(t()) :: %{optional(String.t()) => map()}
  def declared(%__MODULE__{} = registry) do
    for {id, Snodo.Extension.Declared} <- registry.by_id,
        into: %{},
        do: {id, Map.fetch!(registry.options_by_id, id)}
  end

  @doc false
  @spec validate_advertisement!(t(), map(), boolean()) :: :ok
  def validate_advertisement!(%__MODULE__{} = registry, capabilities, subscription_source?)
      when is_map(capabilities) and is_boolean(subscription_source?) do
    advertised = Map.get(capabilities, "extensions", %{})

    Enum.each(advertised, fn {id, settings} ->
      case Map.fetch(registry.by_id, id) do
        {:ok, module} ->
          projected = get_in(registry.initialize_capabilities, [id, :settings]) || settings
          validate_subscription_settings!(module, [settings, projected], subscription_source?)

        :error ->
          raise ArgumentError, "server advertises unregistered extension #{inspect(id)}"
      end
    end)
  end

  defp validate_subscription_settings!(module, settings_maps, subscription_source?) do
    if function_exported?(module, :validate_subscription_settings!, 2) do
      Enum.each(Enum.uniq(settings_maps), fn settings ->
        :ok = module.validate_subscription_settings!(settings, subscription_source?)
      end)
    end
  end

  @doc false
  @spec peer_settings(map(), map()) :: map()
  def peer_settings(client_capabilities, server_capabilities) do
    client_extensions = Map.get(client_capabilities, "extensions", %{})
    server_extensions = Map.get(server_capabilities, "extensions", %{})

    intersect_extensions(client_extensions, server_extensions)
  end

  defp intersect_extensions(client_extensions, server_extensions)
       when is_map(client_extensions) and is_map(server_extensions) do
    Enum.reduce(server_extensions, %{}, fn {name, server_settings}, negotiated ->
      case Map.fetch(client_extensions, name) do
        {:ok, client_settings} ->
          Map.put(negotiated, name, %{client: client_settings, server: server_settings})

        :error ->
          negotiated
      end
    end)
  end

  defp intersect_extensions(_client_extensions, _server_extensions), do: %{}

  @doc false
  @spec negotiate(t(), Context.t()) :: {:ok, Context.t()} | {:error, Error.t()}
  def negotiate(%__MODULE__{} = registry, %Context{} = context) do
    Enum.reduce_while(context.extensions, {:ok, %{}}, fn
      {id, %{client: client, server: server}}, {:ok, negotiated} ->
        case negotiate_one(registry, id, context.protocol_version, client, server) do
          {:ok, settings} -> {:cont, {:ok, Map.put(negotiated, id, settings)}}
          :not_negotiated -> {:cont, {:ok, negotiated}}
          {:error, %Error{} = error} -> {:halt, {:error, error}}
        end

      {_id, _invalid_settings}, {:ok, _negotiated} ->
        {:halt, {:error, Error.invalid_params("Extension settings must be objects")}}
    end)
    |> case do
      {:ok, negotiated} -> {:ok, %{context | extensions: negotiated}}
      {:error, %Error{} = error} -> {:error, error}
    end
  end

  @doc false
  @spec resolve(t(), String.t(), Envelope.t(), Context.t()) ::
          {:ok, Route.t()} | {:error, Error.t()}
  def resolve(
        %__MODULE__{} = registry,
        version,
        %Envelope{} = envelope,
        %Context{} = context
      ) do
    case fetch_route(registry, version, envelope.method) do
      {:ok, route} -> resolve_route(registry, route, envelope, context)
      :error -> {:error, Error.method_not_found(envelope.method)}
    end
  end

  @doc false
  @spec validate(t(), Route.t(), map(), Context.t()) :: :ok | {:error, Error.t()}
  def validate(%__MODULE__{}, %Route{} = route, params, %Context{} = context) do
    safe_callback(route.module, :validate_operation, [route.method.operation, params, context], fn
      :ok -> :ok
      {:error, %Error{} = error} -> {:error, error}
      other -> {:error, Error.internal("Extension validator returned an invalid result", other)}
    end)
  end

  @doc false
  @spec dispatch(t(), Route.t(), map(), Context.t()) ::
          {:ok, Result.t()} | {:error, Error.t()}
  def dispatch(%__MODULE__{}, %Route{} = route, params, %Context{} = context) do
    safe_callback(route.module, :dispatch, [route.method.operation, params, context], fn
      {:ok, %Result{} = result} -> {:ok, result}
      {:error, %Error{} = error} -> {:error, error}
      other -> {:error, Error.internal("Extension dispatcher returned an invalid result", other)}
    end)
  end

  @doc "Wraps core dispatch in advertised, compatible extension middleware."
  @spec around_dispatch(
          t(),
          String.t(),
          term(),
          map(),
          Context.t(),
          continuation()
        ) :: dispatch_result()
  def around_dispatch(
        %__MODULE__{} = registry,
        version,
        operation,
        params,
        %Context{} = context,
        next
      )
      when is_binary(version) and is_map(params) and is_function(next, 1) do
    middleware = middleware_modules(registry, version, context.server_capabilities)

    continuation =
      middleware
      |> Enum.reverse()
      |> Enum.reduce(next, fn module, continuation ->
        fn %Context{} = middleware_context ->
          safe_callback(
            module,
            :around_dispatch,
            [operation, params, middleware_context, continuation],
            &normalize_dispatch_result/1
          )
        end
      end)

    continuation.(context)
  end

  @doc "Applies an advertised extension route's exact-versioned transport policy hook."
  @spec transport_policy(t(), String.t(), Envelope.t(), map(), Policy.t()) ::
          {:ok, Policy.t()} | {:error, Error.t()}
  def transport_policy(
        %__MODULE__{} = registry,
        version,
        %Envelope{} = envelope,
        server_capabilities,
        %Policy{} = base_policy
      )
      when is_binary(version) and is_map(server_capabilities) do
    case fetch_route(registry, version, envelope.method) do
      {:ok, %Route{} = route} ->
        apply_transport_policy(route, envelope, server_capabilities, base_policy)

      :error ->
        {:ok, base_policy}
    end
  end

  @doc false
  # The input schema and authorization policy of a tool an advertised
  # extension serves outside the router, for Streamable HTTP header checks.
  @spec tool_input_schema(t(), String.t(), String.t(), map()) ::
          {:ok, map(), Snodo.Authorization.config()} | :error
  def tool_input_schema(%__MODULE__{} = registry, version, name, server_capabilities)
      when is_binary(version) and is_binary(name) and is_map(server_capabilities) do
    registry
    |> subscription_modules(version, server_capabilities, :tool_input_schema, 2)
    |> Enum.find_value(:error, fn {id, module} ->
      options = Map.fetch!(registry.options_by_id, id)

      case safe_callback(module, :tool_input_schema, [name, options], & &1) do
        {:ok, schema, authorization} when is_map(schema) -> {:ok, schema, authorization}
        _other -> nil
      end
    end)
  end

  @doc "Collects validated, collision-free subscription filter fields from advertised extensions."
  @spec subscription_filters(t(), String.t(), map(), Context.t()) ::
          {:ok, map(), %{optional(String.t()) => map()}} | {:error, Error.t()}
  def subscription_filters(
        %__MODULE__{} = registry,
        version,
        requested_filter,
        %Context{} = context
      )
      when is_binary(version) and is_map(requested_filter) do
    registry
    |> subscription_modules(version, context.server_capabilities, :subscription_filter, 2)
    |> Enum.reduce_while({:ok, %{}, %{}}, fn {id, module}, {:ok, merged, by_id} ->
      collect_subscription_filter(
        id,
        module,
        requested_filter,
        context,
        merged,
        by_id
      )
    end)
  end

  @core_subscription_fields ~w(toolsListChanged promptsListChanged resourcesListChanged resourceSubscriptions)

  @doc false
  def session_subscription_filters(%__MODULE__{} = registry, %Context{} = context) do
    registry
    |> subscription_modules(
      context.protocol_version,
      context.server_capabilities,
      :session_subscription_filter,
      1
    )
    |> Enum.reduce_while({:ok, %{}, context}, fn {id, module}, {:ok, requested, context} ->
      collect_session_filter(registry, id, module, requested, context)
    end)
  end

  defp collect_session_filter(registry, id, module, requested, context) do
    extension_context =
      put_in(context.extension_options[id], Map.fetch!(registry.options_by_id, id))

    with {:ok, filter} <-
           safe_callback(
             module,
             :session_subscription_filter,
             [extension_context],
             &normalize_session_filter/1
           ),
         {:ok, merged} <- merge_subscription_contribution(requested, filter, id) do
      context =
        if map_size(filter) > 0,
          do: put_in(extension_context.extensions[id], %{}),
          else: context

      {:cont, {:ok, merged, context}}
    else
      {:error, %Error{} = error} -> {:halt, {:error, error}}
    end
  end

  defp normalize_session_filter({:ok, filter}) do
    cond do
      not SubscriptionFilter.valid?(filter) ->
        {:error, Error.internal("Extension returned a non-JSON session filter")}

      map_size(Map.take(filter, @core_subscription_fields)) > 0 ->
        {:error, Error.internal("Extension requested a core subscription field")}

      true ->
        {:ok, filter}
    end
  end

  defp normalize_session_filter({:error, %Error{}} = error), do: error

  defp normalize_session_filter(other),
    do: {:error, Error.internal("Extension returned an invalid session filter", other)}

  @doc "Shapes a protocol-neutral event through its negotiated owning extension."
  @spec shape_subscription_event(
          t(),
          SubscriptionEvent.t(),
          Snodo.Envelope.id(),
          Context.t()
        ) :: {:ok, map()} | :drop | {:error, Error.t()}
  def shape_subscription_event(
        %__MODULE__{} = registry,
        %SubscriptionEvent{kind: :extension, extension_id: id} = event,
        subscription_id,
        %Context{} = context
      ) do
    with true <- is_binary(id),
         true <- Map.has_key?(context.extensions, id),
         true <- supports?(registry, id, context.protocol_version),
         {:ok, module} <- Map.fetch(registry.by_id, id),
         true <- function_exported?(module, :shape_subscription_event, 3) do
      safe_callback(
        module,
        :shape_subscription_event,
        [event, subscription_id, context],
        &normalize_subscription_event/1
      )
    else
      _not_available_or_negotiated -> :drop
    end
  end

  @doc false
  @spec shape_result(t(), Route.t(), Result.t(), Context.t()) ::
          {:ok, map()} | {:error, Error.t()}
  def shape_result(%__MODULE__{}, %Route{} = route, %Result{} = result, %Context{} = context) do
    safe_callback(route.module, :shape_result, [route.method.operation, result, context], fn
      shaped when is_map(shaped) ->
        if JSONValue.valid?(shaped),
          do: {:ok, shaped},
          else: {:error, Error.internal("Extension shaped a non-JSON result")}

      other ->
        {:error, Error.internal("Extension shaped an invalid result", other)}
    end)
  end

  @doc false
  @spec shape_error(t(), Route.t(), Error.t(), Context.t()) ::
          {:ok, map()} | {:error, Error.t()}
  def shape_error(%__MODULE__{}, %Route{} = route, %Error{} = error, %Context{} = context) do
    safe_callback(route.module, :shape_error, [error, context], fn
      %{"code" => code, "message" => message} = shaped
      when is_integer(code) and is_binary(message) ->
        if JSONValue.valid?(shaped),
          do: {:ok, shaped},
          else: {:error, Error.internal("Extension shaped a non-JSON error")}

      other ->
        {:error, Error.internal("Extension shaped an invalid error", other)}
    end)
  end

  @doc false
  @spec project_capabilities(t(), String.t(), map()) :: map()
  def project_capabilities(%__MODULE__{} = registry, version, capabilities)
      when is_binary(version) and is_map(capabilities) do
    case Map.fetch(capabilities, "extensions") do
      {:ok, advertised} ->
        enabled =
          Map.new(advertised, fn {id, settings} -> {id, settings} end)
          |> Map.take(compatible_ids(registry, version))

        Map.put(capabilities, "extensions", enabled)

      :error ->
        capabilities
    end
  end

  @doc false
  @spec project_initialize_capabilities(t(), map()) :: map()
  def project_initialize_capabilities(%__MODULE__{} = registry, capabilities) do
    Enum.reduce(registry.initialize_capabilities, capabilities, &project_initialize_capability/2)
  end

  defp project_initialize_capability(
         {id, %{name: name, settings: settings}},
         %{"extensions" => extensions} = caps
       )
       when is_map_key(extensions, id) do
    remaining = Map.delete(extensions, id)

    caps =
      if map_size(remaining) == 0,
        do: Map.delete(caps, "extensions"),
        else: Map.put(caps, "extensions", remaining)

    Map.put(caps, name, settings)
  end

  defp project_initialize_capability(_capability, caps), do: caps

  @doc false
  @spec initialize_tool_owner(t(), String.t(), map(), String.t()) :: module() | nil
  def initialize_tool_owner(registry, "2025-11-25", capabilities, parameter) do
    registry
    |> initialize_tool_adapters(capabilities)
    |> Enum.find_value(fn
      {_id, module, ^parameter} -> module
      _other -> nil
    end)
  end

  def initialize_tool_owner(_registry, _version, _capabilities, _parameter), do: nil

  @doc false
  @spec project_initialize_tools(t(), map(), Context.t()) :: map()
  def project_initialize_tools(registry, %{"tools" => tools} = result, %Context{} = context) do
    adapters = initialize_tool_adapters(registry, context.server_capabilities)

    case adapters do
      [] ->
        result

      adapters ->
        tools = Enum.map(tools, &project_initialize_tool(registry, adapters, &1))
        %{result | "tools" => tools}
    end
  end

  defp project_initialize_tool(registry, adapters, %{"name" => name} = tool) do
    Enum.reduce(adapters, tool, fn {id, module, _parameter}, definition ->
      fields = module.initialize_tool_fields(name, Map.fetch!(registry.options_by_id, id))
      Map.merge(fields, definition)
    end)
  end

  defp initialize_tool_adapters(registry, capabilities) do
    advertised = Map.get(capabilities, "extensions", %{})

    for id <- registry.ordered_ids,
        Map.has_key?(advertised, id),
        %{tool_parameter: parameter} when is_binary(parameter) <-
          [Map.get(registry.initialize_capabilities, id)],
        do: {id, Map.fetch!(registry.by_id, id), parameter}
  end

  @doc false
  @spec shape_initialize_tool_result(t(), Result.t(), Context.t(), String.t()) ::
          {:ok, map()} | {:error, Error.t()} | :unhandled
  def shape_initialize_tool_result(registry, result, %Context{} = context, parameter) do
    owner =
      initialize_tool_owner(
        registry,
        context.protocol_version,
        context.server_capabilities,
        parameter
      )

    case owner do
      nil ->
        :unhandled

      module ->
        safe_callback(
          module,
          :shape_initialize_tool_result,
          [result, context],
          &normalize_initialize_tool_result/1
        )
    end
  end

  defp normalize_initialize_tool_result({:ok, value}) when is_map(value) do
    if JSONValue.valid?(value),
      do: {:ok, value},
      else: {:error, Error.internal("Initialize tool adapter returned a non-JSON result")}
  end

  defp normalize_initialize_tool_result({:error, %Error{}} = error), do: error

  defp normalize_initialize_tool_result(_other),
    do: {:error, Error.internal("Initialize tool adapter returned an invalid result")}

  # A declared extension has no methods: it is advertised with its server
  # settings, negotiates to the client's settings, and applies to every
  # enabled protocol version.
  defp register(%__MODULE__{} = registry, {:declared, id, settings}, protocol_registry) do
    validate_id!(id)

    unless is_map(settings) and not is_struct(settings) and JSONValue.valid?(settings) do
      raise ArgumentError, "declared extension #{inspect(id)} settings must be a JSON object"
    end

    if Map.has_key?(registry.by_id, id) do
      raise ArgumentError, "duplicate extension id #{inspect(id)}"
    end

    %{
      registry
      | by_id: Map.put(registry.by_id, id, Snodo.Extension.Declared),
        options_by_id: Map.put(registry.options_by_id, id, settings),
        versions_by_id:
          Map.put(
            registry.versions_by_id,
            id,
            MapSet.new(ProtocolRegistry.versions(protocol_registry))
          ),
        ordered_ids: registry.ordered_ids ++ [id]
    }
  end

  defp register(%__MODULE__{} = registry, entry, protocol_registry) do
    {extension, options} = normalize_entry!(entry)
    validate_module!(extension)
    id = extension.id()
    validate_id!(id)

    if Map.has_key?(registry.by_id, id) do
      raise ArgumentError, "duplicate extension id #{inspect(id)}"
    end

    methods = extension.methods()

    unless is_list(methods) and methods != [] and Enum.all?(methods, &match?(%Method{}, &1)) do
      raise ArgumentError,
            "extension #{inspect(id)} must declare at least one Snodo.Extension.Method"
    end

    initialize_capabilities = initialize_capabilities!(registry, extension, id, methods, options)

    registry = %{
      registry
      | initialize_capabilities: initialize_capabilities,
        by_id: Map.put(registry.by_id, id, extension),
        options_by_id: Map.put(registry.options_by_id, id, options),
        ordered_ids: registry.ordered_ids ++ [id]
    }

    Enum.reduce(methods, registry, fn method, acc ->
      register_method(acc, id, extension, method, protocol_registry)
    end)
  end

  defp initialize_capabilities!(registry, extension, id, methods, options) do
    capabilities = registry.initialize_capabilities

    if function_exported?(extension, :initialize_capability_name, 0) do
      name = extension.initialize_capability_name()
      taken? = Enum.any?(capabilities, fn {_id, entry} -> entry.name == name end)

      unless is_binary(name) and name != "" and String.valid?(name) and
               name not in @initialize_core_capabilities and not taken? and
               Enum.all?(methods, &(&1.protocol_version == "2025-11-25")) do
        raise ArgumentError,
              "extension #{inspect(id)} must declare a unique initialize capability for 2025-11-25"
      end

      settings = server_settings(extension, options)
      parameter = initialize_tool_parameter!(capabilities, extension, settings)
      Map.put(capabilities, id, %{name: name, settings: settings, tool_parameter: parameter})
    else
      capabilities
    end
  end

  defp initialize_tool_parameter!(capabilities, extension, settings) do
    if function_exported?(extension, :initialize_tool_parameter, 1) do
      validate_initialize_tool_parameter!(
        extension.initialize_tool_parameter(settings),
        capabilities,
        extension
      )
    end
  end

  defp validate_initialize_tool_parameter!(nil, _capabilities, _extension), do: nil

  defp validate_initialize_tool_parameter!(parameter, capabilities, extension) do
    taken? = Enum.any?(capabilities, fn {_id, entry} -> entry.tool_parameter == parameter end)
    callbacks = [around_dispatch: 4, initialize_tool_fields: 2, shape_initialize_tool_result: 2]

    unless parameter == "task" and not taken? and
             Enum.all?(callbacks, fn {name, arity} ->
               function_exported?(extension, name, arity)
             end) do
      raise ArgumentError,
            "extension #{inspect(extension)} must be the sole initialize adapter for the tools/call task parameter and define its callbacks"
    end

    parameter
  end

  defp register_method(registry, id, extension, %Method{} = method, protocol_registry) do
    method = Method.validate!(method)
    profile = fetch_profile!(protocol_registry, method.protocol_version)

    if Enum.any?(profile.methods, &(&1.name == method.name)) do
      raise ArgumentError,
            "extension method #{inspect(method.name)} collides with the #{method.protocol_version} core catalog"
    end

    key = {method.protocol_version, method.name}

    if Map.has_key?(registry.routes, key) do
      raise ArgumentError,
            "extension method #{inspect(method.name)} is already registered for #{method.protocol_version}"
    end

    route = %Route{extension_id: id, module: extension, method: method}

    versions =
      Map.update(
        registry.versions_by_id,
        id,
        MapSet.new([method.protocol_version]),
        fn existing ->
          MapSet.put(existing, method.protocol_version)
        end
      )

    %{registry | routes: Map.put(registry.routes, key, route), versions_by_id: versions}
  end

  defp fetch_profile!(protocol_registry, version) do
    case ProtocolRegistry.fetch(protocol_registry, version) do
      {:ok, protocol} -> protocol.profile()
      {:error, _error} -> raise ArgumentError, "extension targets unavailable protocol #{version}"
    end
  end

  defp fetch_route(registry, version, method) do
    Map.fetch(registry.routes, {version, method})
  end

  defp resolve_route(registry, route, envelope, context) do
    if Map.has_key?(context.extensions, route.extension_id) or
         admits_undeclared_client?(route, context) do
      case Inspector.inspect_method(route.method.rule, envelope, :client_to_server) do
        :ok -> {:ok, route}
        {:error, %Error{} = error} -> {:error, error}
      end
    else
      missing_capability_error(registry, route, envelope.method, context)
    end
  end

  defp admits_undeclared_client?(%Route{method: method, extension_id: id}, context) do
    method.client_capability == :optional and
      advertised?(context.server_capabilities, id) and
      not advertised?(context.client_capabilities, id)
  end

  defp missing_capability_error(registry, route, method, context) do
    module = Map.fetch!(registry.by_id, route.extension_id)

    if advertised?(context.server_capabilities, route.extension_id) and
         not advertised?(context.client_capabilities, route.extension_id) and
         function_exported?(module, :missing_capability_error, 2) do
      safe_callback(module, :missing_capability_error, [method, context], fn
        %Error{} = error ->
          {:error, error}

        :method_not_found ->
          {:error, Error.method_not_found(method)}

        other ->
          {:error,
           Error.internal("Extension missing_capability_error returned an invalid result", other)}
      end)
    else
      {:error, Error.method_not_found(method)}
    end
  end

  defp negotiate_one(registry, id, version, client, server)
       when is_map(client) and is_map(server) do
    with true <- supports?(registry, id, version),
         {:ok, module} <- Map.fetch(registry.by_id, id) do
      safe_callback(module, :negotiate, [client, server], fn
        {:ok, settings} when is_map(settings) ->
          {:ok, settings}

        :not_negotiated ->
          :not_negotiated

        {:error, %Error{} = error} ->
          {:error, error}

        other ->
          {:error, Error.internal("Extension negotiation returned an invalid result", other)}
      end)
    else
      _unavailable -> :not_negotiated
    end
  end

  defp negotiate_one(_registry, _id, _version, _client, _server) do
    {:error, Error.invalid_params("Extension settings must be objects")}
  end

  defp compatible_ids(registry, version) do
    Enum.filter(registry.ordered_ids, &supports?(registry, &1, version))
  end

  defp middleware_modules(registry, version, server_capabilities) do
    advertised = Map.get(server_capabilities, "extensions", %{})

    registry
    |> compatible_ids(version)
    |> Enum.filter(&Map.has_key?(advertised, &1))
    |> Enum.map(&Map.fetch!(registry.by_id, &1))
    |> Enum.filter(&function_exported?(&1, :around_dispatch, 4))
  end

  defp subscription_modules(registry, version, server_capabilities, callback, arity) do
    advertised = Map.get(server_capabilities, "extensions", %{})

    registry
    |> compatible_ids(version)
    |> Enum.filter(&Map.has_key?(advertised, &1))
    |> Enum.map(&{&1, Map.fetch!(registry.by_id, &1)})
    |> Enum.filter(fn {_id, module} -> function_exported?(module, callback, arity) end)
  end

  defp subscription_filter(module, requested_filter, context) do
    safe_callback(module, :subscription_filter, [requested_filter, context], fn
      {:ok, contribution} when is_map(contribution) ->
        cond do
          not SubscriptionFilter.valid?(contribution) ->
            {:error, Error.internal("Extension returned a non-JSON subscription filter")}

          not SubscriptionFilter.subset?(contribution, requested_filter) ->
            {:error, Error.internal("Extension accepted subscription filters not requested")}

          true ->
            {:ok, contribution}
        end

      {:error, %Error{} = error} ->
        {:error, error}

      other ->
        {:error, Error.internal("Extension returned an invalid subscription filter", other)}
    end)
  end

  defp collect_subscription_filter(id, module, requested, context, merged, by_id) do
    with {:ok, contribution} <- subscription_filter(module, requested, context),
         {:ok, next} <- merge_subscription_contribution(merged, contribution, id) do
      {:cont, {:ok, next, Map.put(by_id, id, contribution)}}
    else
      {:error, %Error{} = error} -> {:halt, {:error, error}}
    end
  end

  defp merge_subscription_contribution(merged, contribution, id) do
    case SubscriptionFilter.merge(merged, contribution) do
      {:ok, next} ->
        {:ok, next}

      {:error, collisions} ->
        {:error,
         Error.internal(
           "Extension subscription filters collide",
           %{extension: id, keys: collisions}
         )}
    end
  end

  defp normalize_subscription_event(shaped) when is_map(shaped) do
    if JSONValue.valid?(shaped),
      do: {:ok, shaped},
      else: {:error, Error.internal("Extension shaped a non-JSON subscription event")}
  end

  defp normalize_subscription_event(:drop), do: :drop

  defp normalize_subscription_event(other) do
    {:error, Error.internal("Extension shaped an invalid subscription event", other)}
  end

  defp apply_transport_policy(route, envelope, server_capabilities, base_policy) do
    if advertised?(server_capabilities, route.extension_id) and
         function_exported?(route.module, :transport_policy, 2) do
      safe_callback(route.module, :transport_policy, [envelope, base_policy], fn
        %Policy{} = policy ->
          {:ok, policy}

        other ->
          {:error, Error.internal("Extension transport_policy returned an invalid result", other)}
      end)
    else
      {:ok, base_policy}
    end
  end

  defp advertised?(capabilities, id) do
    case Map.get(capabilities, "extensions", %{}) do
      extensions when is_map(extensions) -> Map.has_key?(extensions, id)
      _invalid -> false
    end
  end

  defp supports?(registry, id, version) do
    case Map.fetch(registry.versions_by_id, id) do
      {:ok, versions} -> MapSet.member?(versions, version)
      :error -> false
    end
  end

  defp normalize_entry!(extension) when is_atom(extension), do: {extension, []}

  defp normalize_entry!({extension, options}) when is_atom(extension) and is_map(options),
    do: {extension, options}

  defp normalize_entry!({extension, options}) when is_atom(extension) and is_list(options) do
    if Keyword.keyword?(options) do
      {extension, options}
    else
      raise ArgumentError, "extension options must be a keyword list or map"
    end
  end

  defp normalize_entry!({_extension, _options}) do
    raise ArgumentError, "extension entries must be modules or {module, keyword/map options}"
  end

  defp normalize_entry!(_entry) do
    raise ArgumentError, "extension entries must be modules or {module, keyword/map options}"
  end

  defp validate_module!(module) when is_atom(module) do
    case Code.ensure_loaded(module) do
      {:module, ^module} ->
        :ok

      _not_loaded ->
        raise ArgumentError, "extension module #{inspect(module)} could not be loaded"
    end

    Enum.each(@required_callbacks, fn {function, arity} ->
      unless function_exported?(module, function, arity) do
        raise ArgumentError,
              "extension module #{inspect(module)} does not export #{function}/#{arity}"
      end
    end)

    filter? = function_exported?(module, :subscription_filter, 2)
    shaper? = function_exported?(module, :shape_subscription_event, 3)

    if filter? != shaper? or
         (function_exported?(module, :session_subscription_filter, 1) and not filter?) do
      raise ArgumentError,
            "extension module #{inspect(module)} must export both subscription_filter/2 and shape_subscription_event/3"
    end
  end

  @doc false
  @spec validate_client_extensions(term()) :: :ok | {:error, Error.t()}
  def validate_client_extensions(extensions) do
    if is_map(extensions) and not is_struct(extensions) and
         Enum.all?(extensions, fn {id, settings} ->
           valid_id?(id) and is_map(settings) and not is_struct(settings) and
             JSONValue.valid?(settings)
         end),
       do: :ok,
       else: {:error, Error.invalid_params("Client extensions must map valid names to objects")}
  end

  @doc false
  @spec valid_id?(term()) :: boolean()
  def valid_id?(id), do: is_binary(id) and Regex.match?(@extension_id, id)

  defp validate_id!(id) do
    unless valid_id?(id) do
      raise ArgumentError, "extension id must be a namespaced MCP capability key"
    end
  end

  defp normalize_dispatch_result({:ok, %Result{}} = result), do: result
  defp normalize_dispatch_result({:error, %Error{}} = result), do: result

  defp normalize_dispatch_result(other) do
    {:error, Error.internal("Extension around_dispatch returned an invalid result", other)}
  end

  defp safe_callback(module, function, args, normalize) do
    module
    |> apply(function, args)
    |> normalize.()
  rescue
    exception ->
      {:error, Error.internal("Extension callback raised", {exception, __STACKTRACE__})}
  catch
    kind, reason ->
      {:error, Error.internal("Extension callback terminated", {kind, reason, __STACKTRACE__})}
  end
end
