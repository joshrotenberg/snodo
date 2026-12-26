defmodule Snodo.Extensions.Events.Catalog do
  @moduledoc false

  alias Snodo.Error
  alias Snodo.Extensions.Events.Wire
  alias Snodo.Pagination
  alias Snodo.Result
  alias Snodo.Transport.ParamHeaders

  @doc false
  def new(definitions) when is_list(definitions) do
    catalog = Map.new(definitions, &entry!/1)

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
      _missing -> {:error, %Error{code: -32_023, message: "Unknown event", kind: :extension}}
    end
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
          opts}
       )
       when is_binary(name) and byte_size(name) > 0 and is_list(opts) do
    poll = Keyword.fetch!(opts, :poll)
    authorize = Keyword.fetch!(opts, :authorize)
    visible? = Keyword.get(opts, :visible?)

    descriptor =
      descriptor
      |> Map.put_new("description", name)
      |> Map.put("delivery", ["poll"])

    validate_descriptor!(descriptor, input, payload)
    parameter_mirrors = parameter_mirrors!(input)

    unless is_function(poll, 2) and is_function(authorize, 2) and
             (is_nil(visible?) or is_function(visible?, 1)) do
      raise ArgumentError, "Invalid Events callbacks"
    end

    {name,
     %{
       descriptor: descriptor,
       poll: poll,
       authorize: authorize,
       visible?: visible?,
       parameter_mirrors: parameter_mirrors
     }}
  end

  defp entry!(_definition), do: raise(ArgumentError, "Invalid Events definition")

  defp validate_descriptor!(descriptor, input, payload) do
    unless Wire.valid?(descriptor) and object_schema?(input) and object_schema?(payload) and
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
