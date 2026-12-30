defmodule Snodo.Extensions.Events.Catalog do
  @moduledoc false

  alias Snodo.Error
  alias Snodo.JSONValue
  alias Snodo.Pagination
  alias Snodo.Result
  alias Snodo.Transport.ParamHeaders

  @doc false
  def new(definitions, webhooks? \\ false) when is_list(definitions) do
    catalog = Map.new(definitions, &entry!(&1, webhooks?))

    if map_size(catalog) != length(definitions) do
      raise ArgumentError, "Duplicate Events catalog name"
    end

    catalog
  end

  @doc false
  def list(catalog, params, context, pagination) do
    descriptors =
      catalog
      |> Enum.sort()
      |> Enum.flat_map(fn {_name, event} ->
        if visible?(event, context), do: [event.descriptor], else: []
      end)

    with {:ok, page} <-
           Pagination.page(
             Result.structured(descriptors),
             context.protocol_version,
             :events_list,
             params,
             pagination
           ) do
      result = %{"resultType" => "complete", "events" => page.value}

      result =
        case page.metadata do
          %{next_cursor: cursor} -> Map.put(result, "nextCursor", cursor)
          _final -> result
        end

      {:ok, Result.structured(result)}
    end
  end

  @doc false
  def fetch(catalog, name, context) do
    with {:ok, event} <- Map.fetch(catalog, name),
         true <- visible?(event, context) do
      {:ok, event}
    else
      _missing -> {:error, not_found_error()}
    end
  end

  @doc false
  @spec not_found_error() :: Error.t()
  def not_found_error do
    %Error{code: -32_023, message: "Unknown event", kind: :extension, data: %{"kind" => "event"}}
  end

  defp visible?(%{visible?: nil}, _context), do: true

  defp visible?(event, context) do
    case event.visible?.(context) do
      true -> true
      false -> false
    end
  end

  defp entry!(
         {%{"name" => name, "inputSchema" => input, "payloadSchema" => payload} = descriptor,
          opts},
         webhooks?
       )
       when is_binary(name) and byte_size(name) > 0 and is_list(opts) do
    poll = poll_source!(Keyword.get(opts, :poll))
    push = Keyword.get(opts, :push)
    webhook = if webhooks? and Keyword.get(opts, :webhook, false) == true, do: true
    authorize = Keyword.fetch!(opts, :authorize)
    visible? = Keyword.get(opts, :visible?)

    descriptor =
      descriptor
      |> Map.put_new("description", name)
      |> Map.put("delivery", delivery!(poll, push, webhook))

    validate_descriptor!(descriptor, input, payload)
    parameter_mirrors = parameter_mirrors!(input)

    unless is_function(authorize, 2) and (is_nil(visible?) or is_function(visible?, 1)) do
      raise ArgumentError, "Invalid Events callbacks"
    end

    {name,
     %{
       descriptor: descriptor,
       poll: poll,
       push: push,
       webhook: webhook,
       authorize: authorize,
       visible?: visible?,
       parameter_mirrors: parameter_mirrors
     }}
  end

  defp entry!(_definition, _webhooks?), do: raise(ArgumentError, "Invalid Events definition")

  defp delivery!(poll, push, webhook) do
    delivery =
      for {mode, source} <- [{"poll", poll}, {"push", push}, {"webhook", webhook}],
          not is_nil(source),
          do: mode

    if delivery == [] or not valid_push?(push) do
      raise ArgumentError, "Invalid Events delivery source"
    end

    delivery
  end

  defp poll_source!(nil), do: nil
  defp poll_source!(callback) when is_function(callback, 2), do: {:replay, callback}
  defp poll_source!({:live, callback}) when is_function(callback, 2), do: {:live, callback}
  defp poll_source!(_source), do: raise(ArgumentError, "Invalid Events delivery source")

  defp valid_push?(nil), do: true

  defp valid_push?({module, _options}) when is_atom(module) do
    Code.ensure_loaded?(module) and function_exported?(module, :open, 3) and
      function_exported?(module, :next, 2) and function_exported?(module, :close, 3)
  end

  defp valid_push?(_invalid), do: false

  defp validate_descriptor!(descriptor, input, payload) do
    unless JSONValue.valid_utf8?(descriptor) and object_schema?(input) and object_schema?(payload) and
             is_binary(descriptor["description"]) and optional_object?(descriptor, "_meta") do
      raise ArgumentError, "Invalid Events descriptor"
    end
  end

  defp parameter_mirrors!(input) do
    case ParamHeaders.annotations(input) do
      {:ok, annotations} -> ParamHeaders.mirrors(annotations)
      {:error, reason} -> raise ArgumentError, "Invalid Events x-mcp-header annotation: #{reason}"
    end
  end

  defp object_schema?(%{"type" => "object"}), do: true
  defp object_schema?(_schema), do: false

  defp optional_object?(map, key), do: not Map.has_key?(map, key) or is_map(map[key])
end
