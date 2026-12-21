defmodule Snodo.OAuth.AuthorizationServer.Client do
  @moduledoc """
  A client the authorization server knows: registered through dynamic client
  registration, configured by the application, or described by a client ID
  metadata document.

  | Field | Meaning |
  |---|---|
  | `:client_id` | The client identifier; an `https` URL for a metadata document client |
  | `:client_secret_hash` | The SHA-256 digest of the client secret, or `nil` for a public client |
  | `:token_endpoint_auth_method` | `"none"`, `"client_secret_basic"`, or `"client_secret_post"` |
  | `:redirect_uris` | Registered redirect URIs |
  | `:grant_types` | `"authorization_code"`, and `"refresh_token"` when the client may refresh |
  | `:scope` | The scopes the client may request, or `nil` for any supported scope |
  | `:client_name` | The name to show on a consent page, or `nil` |
  | `:metadata` | Other registered metadata, echoed in the registration response |
  | `:source` | `:registration`, `:configured`, or `:metadata_document` |
  | `:issued_at` | Unix seconds |
  | `:expires_at` | For a metadata document client, when the cached document goes stale; otherwise `nil` |

  ## Redirect URIs

  A redirect URI is accepted at registration when it is absolute, has no
  fragment, and uses `https`, `http` to a loopback host (`127.0.0.1`,
  `[::1]`, or `localhost`), or a private-use scheme containing a period
  such as `com.example.app:/callback` (RFC 8252 section 7.1).

  An authorization request's `redirect_uri` must equal a registered one,
  except that a loopback `http` redirect URI matches on any port (RFC 8252
  section 7.3): native clients such as Claude Code bind an ephemeral port
  for each authorization.
  """

  alias Snodo.OAuth.AuthorizationServer.Secret

  @enforce_keys [:client_id, :token_endpoint_auth_method, :redirect_uris, :source]
  defstruct [
    :client_id,
    :client_secret_hash,
    :token_endpoint_auth_method,
    :scope,
    :client_name,
    :source,
    :issued_at,
    :expires_at,
    redirect_uris: [],
    grant_types: ["authorization_code"],
    metadata: %{}
  ]

  @type source :: :registration | :configured | :metadata_document

  @type t :: %__MODULE__{
          client_id: String.t(),
          client_secret_hash: String.t() | nil,
          token_endpoint_auth_method: String.t(),
          redirect_uris: [String.t()],
          grant_types: [String.t()],
          scope: [String.t()] | nil,
          client_name: String.t() | nil,
          metadata: %{optional(String.t()) => term()},
          source: source(),
          issued_at: integer() | nil,
          expires_at: integer() | nil
        }

  @loopback ["127.0.0.1", "::1", "localhost"]
  @secret_methods ["client_secret_basic", "client_secret_post"]
  @grant_types ["authorization_code", "refresh_token"]
  @max_redirect_uris 10
  @max_uri_bytes 2_048
  @max_string_bytes 512
  @scope_token ~r/\A[\x21\x23-\x5B\x5D-\x7E]+\z/

  # Registration metadata that is stored and echoed. Other fields are
  # ignored, as RFC 7591 section 2 allows.
  @echoed ~w(client_uri logo_uri tos_uri policy_uri software_id software_version)

  @doc false
  @spec public?(t()) :: boolean()
  def public?(%__MODULE__{token_endpoint_auth_method: method}), do: method == "none"

  @doc false
  @spec secret_methods() :: [String.t()]
  def secret_methods, do: @secret_methods

  @doc """
  Builds a client from registration metadata, without credentials.

  `source` decides the default and the permitted values of
  `token_endpoint_auth_method`: a registration defaults to
  `client_secret_basic` (RFC 7591 section 2) and a metadata document to
  `none`, the only method this server allows for one. Returns
  `{:error, error_code, description}` with an RFC 7591 error code.
  """
  @spec from_metadata(map(), source()) ::
          {:ok, t()}
          | {:error, String.t(), String.t()}
  def from_metadata(metadata, source) when is_map(metadata) and is_atom(source) do
    with {:ok, redirect_uris} <- redirect_uris(metadata["redirect_uris"]),
         {:ok, method} <- auth_method(metadata["token_endpoint_auth_method"], source),
         {:ok, grant_types} <- grant_types(metadata["grant_types"]),
         :ok <- response_types(metadata["response_types"]),
         {:ok, scope} <- scope(metadata["scope"]),
         {:ok, client_name} <- optional_string(metadata, "client_name"),
         {:ok, echoed} <- echoed(metadata) do
      {:ok,
       %__MODULE__{
         client_id: metadata["client_id"],
         token_endpoint_auth_method: method,
         redirect_uris: redirect_uris,
         grant_types: grant_types,
         scope: scope,
         client_name: client_name,
         metadata: echoed,
         source: source
       }}
    end
  end

  def from_metadata(_metadata, _source),
    do: {:error, "invalid_client_metadata", "client metadata must be a JSON object"}

  @doc false
  # A configured client: string-key metadata plus "client_id" and, for a
  # confidential client, "client_secret". Raises on invalid input, since
  # this runs when the application builds its configuration.
  @spec configured!(map()) :: t()
  def configured!(%{} = metadata) do
    client_id = metadata["client_id"]
    secret = metadata["client_secret"]

    unless is_binary(client_id) and client_id != "" and not url?(client_id) do
      raise ArgumentError,
            "a configured client needs a \"client_id\" that is not an https URL, " <>
              "got: #{inspect(client_id)}"
    end

    metadata =
      Map.put_new(
        metadata,
        "token_endpoint_auth_method",
        if(secret, do: "client_secret_basic", else: "none")
      )

    case from_metadata(metadata, :configured) do
      {:ok, client} ->
        %{client | client_secret_hash: secret_hash!(client, secret)}

      {:error, _code, description} ->
        raise ArgumentError, "configured client #{inspect(client_id)}: #{description}"
    end
  end

  def configured!(other),
    do: raise(ArgumentError, "a configured client must be a map, got: #{inspect(other)}")

  defp secret_hash!(%__MODULE__{token_endpoint_auth_method: "none"}, nil), do: nil

  defp secret_hash!(%__MODULE__{token_endpoint_auth_method: "none", client_id: id}, _secret),
    do: raise(ArgumentError, "configured client #{inspect(id)}: a public client has no secret")

  defp secret_hash!(%__MODULE__{}, secret) when is_binary(secret) and byte_size(secret) >= 16,
    do: Secret.hash(secret)

  defp secret_hash!(%__MODULE__{client_id: id}, _secret),
    do:
      raise(
        ArgumentError,
        "configured client #{inspect(id)}: a confidential client needs a " <>
          "\"client_secret\" of at least 16 bytes"
      )

  @doc false
  # The RFC 7591 registration response for a client and, when it is
  # confidential, its new secret.
  @spec registration_response(t(), String.t() | nil) :: map()
  def registration_response(%__MODULE__{} = client, secret) do
    client.metadata
    |> Map.merge(%{
      "client_id" => client.client_id,
      "client_id_issued_at" => client.issued_at,
      "redirect_uris" => client.redirect_uris,
      "grant_types" => client.grant_types,
      "response_types" => ["code"],
      "token_endpoint_auth_method" => client.token_endpoint_auth_method
    })
    |> put_optional("client_name", client.client_name)
    |> put_optional("scope", client.scope && Enum.join(client.scope, " "))
    |> put_secret(secret)
  end

  defp put_secret(response, nil), do: response

  defp put_secret(response, secret),
    do: Map.merge(response, %{"client_secret" => secret, "client_secret_expires_at" => 0})

  defp put_optional(map, _key, nil), do: map
  defp put_optional(map, key, value), do: Map.put(map, key, value)

  @doc """
  Whether `candidate` may receive the redirect for `client`: equal to a
  registered redirect URI, or a loopback `http` redirect URI that differs
  only in its port.
  """
  @spec redirect_uri_allowed?(t(), String.t()) :: boolean()
  def redirect_uri_allowed?(%__MODULE__{redirect_uris: registered}, candidate)
      when is_binary(candidate) do
    Enum.any?(registered, &redirect_match?(&1, candidate))
  end

  def redirect_uri_allowed?(%__MODULE__{}, _candidate), do: false

  defp redirect_match?(same, same), do: true

  defp redirect_match?(registered, candidate) do
    with {:ok, %URI{scheme: "http", host: host} = r} when host in @loopback <- URI.new(registered),
         {:ok, %URI{scheme: "http", host: ^host, fragment: nil} = c} <- URI.new(candidate) do
      r.path == c.path and r.query == c.query and r.userinfo == c.userinfo
    else
      _other -> false
    end
  end

  @doc false
  @spec valid_redirect_uri?(term()) :: boolean()
  def valid_redirect_uri?(uri) when is_binary(uri) and byte_size(uri) <= @max_uri_bytes do
    case URI.new(uri) do
      {:ok, %URI{fragment: nil, scheme: "https", host: host}} when host not in [nil, ""] ->
        true

      {:ok, %URI{fragment: nil, scheme: "http", host: host}} ->
        host in @loopback

      {:ok, %URI{fragment: nil, scheme: scheme}} when is_binary(scheme) ->
        scheme not in ["http", "https"] and String.contains?(scheme, ".")

      _other ->
        false
    end
  end

  def valid_redirect_uri?(_uri), do: false

  @doc false
  # Whether a client ID names a client ID metadata document: an https URL.
  @spec url?(term()) :: boolean()
  def url?("https://" <> _rest), do: true
  def url?("http://" <> _rest), do: true
  def url?(_client_id), do: false

  defp redirect_uris([_ | _] = uris) when length(uris) <= @max_redirect_uris do
    if Enum.all?(uris, &valid_redirect_uri?/1),
      do: {:ok, Enum.uniq(uris)},
      else:
        {:error, "invalid_redirect_uri",
         "each redirect URI must be absolute, without a fragment, and use https, " <>
           "http to a loopback host, or a private-use scheme"}
  end

  defp redirect_uris(_other),
    do:
      {:error, "invalid_redirect_uri",
       "redirect_uris must list between 1 and #{@max_redirect_uris} URIs"}

  defp auth_method(nil, :registration), do: {:ok, "client_secret_basic"}
  defp auth_method(nil, _source), do: {:ok, "none"}
  defp auth_method("none", _source), do: {:ok, "none"}

  defp auth_method(method, source)
       when method in @secret_methods and source != :metadata_document,
       do: {:ok, method}

  defp auth_method(method, :metadata_document),
    do:
      {:error, "invalid_client_metadata",
       "a client ID metadata document must use token_endpoint_auth_method \"none\", " <>
         "got: #{inspect(method)}"}

  defp auth_method(method, _source),
    do:
      {:error, "invalid_client_metadata",
       "unsupported token_endpoint_auth_method: #{inspect(method)}"}

  defp grant_types(nil), do: {:ok, ["authorization_code"]}

  defp grant_types(types) when is_list(types) do
    cond do
      not Enum.all?(types, &(&1 in @grant_types)) ->
        {:error, "invalid_client_metadata",
         "grant_types may contain only authorization_code and refresh_token"}

      "authorization_code" not in types ->
        {:error, "invalid_client_metadata", "grant_types must include authorization_code"}

      true ->
        {:ok, Enum.filter(@grant_types, &(&1 in types))}
    end
  end

  defp grant_types(_other),
    do: {:error, "invalid_client_metadata", "grant_types must be a list of strings"}

  defp response_types(nil), do: :ok
  defp response_types(["code"]), do: :ok

  defp response_types(_other),
    do: {:error, "invalid_client_metadata", "response_types may contain only \"code\""}

  defp scope(nil), do: {:ok, nil}

  defp scope(scope) when is_binary(scope) and byte_size(scope) <= @max_string_bytes do
    scopes = String.split(scope, " ", trim: true)

    if scopes != [] and Enum.all?(scopes, &Regex.match?(@scope_token, &1)),
      do: {:ok, Enum.uniq(scopes)},
      else: {:error, "invalid_client_metadata", "scope must be a space-separated list of scopes"}
  end

  defp scope(_other),
    do: {:error, "invalid_client_metadata", "scope must be a space-separated list of scopes"}

  defp optional_string(metadata, key) do
    case metadata[key] do
      nil ->
        {:ok, nil}

      value when is_binary(value) and byte_size(value) <= @max_string_bytes ->
        {:ok, value}

      _other ->
        {:error, "invalid_client_metadata",
         "#{key} must be a string of at most #{@max_string_bytes} bytes"}
    end
  end

  defp echoed(metadata) do
    Enum.reduce_while(@echoed, {:ok, %{}}, fn key, {:ok, acc} ->
      case optional_string(metadata, key) do
        {:ok, nil} -> {:cont, {:ok, acc}}
        {:ok, value} -> {:cont, {:ok, Map.put(acc, key, value)}}
        error -> {:halt, error}
      end
    end)
  end
end
