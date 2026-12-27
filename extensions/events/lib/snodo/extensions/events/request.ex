defmodule Snodo.Extensions.Events.Request do
  @moduledoc false

  alias Snodo.Error
  alias Snodo.Extensions.Events.Catalog
  alias Snodo.Transport.StreamableHTTP

  def valid?(params) do
    name = Map.get(params, "name")
    arguments = Map.get(params, "arguments", %{})
    cursor = Map.get(params, "cursor")

    is_binary(name) and byte_size(name) > 0 and is_map(arguments) and
      (is_nil(cursor) or is_binary(cursor)) and whole_number?(Map.get(params, "maxAgeMs", 0), 0)
  end

  def admit(catalog, name, arguments, context, mode, validator) do
    with {:ok, event} <- Catalog.fetch(catalog, name, context),
         :ok <- validate_headers(event, arguments, context),
         :ok <- validate_arguments(validator, arguments, event.descriptor["inputSchema"]),
         :ok <- authorize(event, arguments, context, mode),
         {:ok, source} <- source(event, mode) do
      {:ok, event.descriptor, source}
    end
  end

  def validate_headers(event, arguments, context),
    do:
      StreamableHTTP.validate_parameter_headers(
        context.transport,
        arguments,
        event.parameter_mirrors
      )

  def named_http_policy(policy, mode) do
    %{
      policy
      | stream_mode: mode,
        stream_keepalive?: mode != :sse,
        required_headers: Enum.uniq(["mcp-name" | policy.required_headers]),
        mirrored_headers:
          Map.put(policy.mirrored_headers, "mcp-name", %{
            path: ["params", "name"],
            encoding: :base64_sentinel
          })
    }
  end

  def whole_number?(value, minimum) when is_number(value),
    do: value >= minimum and trunc(value) == value

  def whole_number?(_value, _minimum), do: false

  def max_age(%{"maxAgeMs" => value}, cursor) when is_binary(cursor), do: trunc(value)
  def max_age(_params, _cursor), do: nil

  defp validate_arguments(validator, arguments, schema) do
    case validator.validate(arguments, schema) do
      :ok -> :ok
      {:error, _reason} -> {:error, Error.invalid_params("Invalid Events arguments")}
    end
  end

  defp authorize(event, arguments, context, mode) do
    case event.authorize.(arguments, context) do
      :ok -> :ok
      :forbidden -> {:error, Error.authorization(-32_024, "Events #{mode} forbidden")}
    end
  end

  defp source(event, mode) do
    case Map.fetch!(event, mode) do
      nil ->
        {:error,
         %Error{
           code: -32_026,
           message: "Unsupported Events delivery mode",
           kind: :extension,
           data: %{"feature" => "deliveryMode", "value" => Atom.to_string(mode)}
         }}

      source ->
        {:ok, source}
    end
  end
end
