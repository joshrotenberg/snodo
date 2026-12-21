defmodule Snodo.OAuth.AuthorizationServer.ClientMetadataDocument do
  @moduledoc false
  # Fetches and validates a client ID metadata document. The client ID is
  # an https URL with a path; the document at it is a JSON object whose
  # client_id equals the URL. Before fetching, every address the host
  # resolves to must be public, unless the configuration allows private
  # addresses (tests). Redirects are not followed.

  import Bitwise

  alias Snodo.OAuth.AuthorizationServer.Client

  @loopback ["localhost", "127.0.0.1", "::1"]

  @spec fetch(String.t(), map()) :: {:ok, Client.t(), non_neg_integer()} | {:error, String.t()}
  def fetch(url, config) do
    with {:ok, uri} <- check_url(url, config),
         :ok <- check_addresses(uri.host, config),
         {:ok, body, headers} <- get(url, config),
         {:ok, document} <- decode(body),
         :ok <- same_client_id(document, url),
         {:ok, client} <- client(document) do
      {:ok, client, ttl(headers, config)}
    end
  end

  defp check_url(url, config) do
    case URI.new(url) do
      {:ok, %URI{fragment: nil, userinfo: nil, host: host, path: path} = uri}
      when is_binary(host) and host != "" and path not in [nil, "", "/"] ->
        if dot_segment?(path),
          do: {:error, "the URL must not contain dot segments"},
          else: check_scheme(uri, config)

      _other ->
        {:error, "the client ID must be an https URL with a path and no fragment"}
    end
  end

  defp check_scheme(%URI{scheme: "https"} = uri, _config), do: {:ok, uri}

  defp check_scheme(%URI{scheme: "http", host: host} = uri, %{allow_private_addresses: true})
       when host in @loopback,
       do: {:ok, uri}

  defp check_scheme(%URI{}, _config), do: {:error, "the URL must use https"}

  defp dot_segment?(path), do: path |> String.split("/") |> Enum.any?(&(&1 in [".", ".."]))

  defp check_addresses(_host, %{allow_private_addresses: true}), do: :ok

  defp check_addresses(host, _config) do
    case addresses(host) do
      [] ->
        {:error, "the host does not resolve"}

      addresses ->
        if Enum.all?(addresses, &public?/1),
          do: :ok,
          else: {:error, "the host resolves to a non-public address"}
    end
  end

  defp addresses(host) do
    charlist = String.to_charlist(host)

    case :inet.parse_address(charlist) do
      {:ok, address} ->
        [address]

      {:error, _not_literal} ->
        for family <- [:inet, :inet6],
            {:ok, found} <- [:inet.getaddrs(charlist, family)],
            address <- found,
            do: address
    end
  end

  # Special-purpose IPv4 ranges (RFC 6890 and successors) as
  # {network, prefix length}: this network, private, shared, loopback,
  # link-local, protocol assignments, documentation, benchmarking,
  # multicast, and reserved.
  @ipv4_blocked [
    {{0, 0, 0, 0}, 8},
    {{10, 0, 0, 0}, 8},
    {{100, 64, 0, 0}, 10},
    {{127, 0, 0, 0}, 8},
    {{169, 254, 0, 0}, 16},
    {{172, 16, 0, 0}, 12},
    {{192, 0, 0, 0}, 24},
    {{192, 0, 2, 0}, 24},
    {{192, 168, 0, 0}, 16},
    {{198, 18, 0, 0}, 15},
    {{198, 51, 100, 0}, 24},
    {{203, 0, 113, 0}, 24},
    {{224, 0, 0, 0}, 4},
    {{240, 0, 0, 0}, 4}
  ]

  # Unspecified, loopback, unique local, link-local, multicast, and
  # documentation IPv6 ranges.
  @ipv6_blocked [
    {{0, 0, 0, 0, 0, 0, 0, 0}, 128},
    {{0, 0, 0, 0, 0, 0, 0, 1}, 128},
    {{0xFC00, 0, 0, 0, 0, 0, 0, 0}, 7},
    {{0xFE80, 0, 0, 0, 0, 0, 0, 0}, 10},
    {{0xFF00, 0, 0, 0, 0, 0, 0, 0}, 8},
    {{0x2001, 0x0DB8, 0, 0, 0, 0, 0, 0}, 32}
  ]

  @doc false
  @spec public?(:inet.ip_address()) :: boolean()
  def public?({0, 0, 0, 0, 0, 0xFFFF, hi, lo}),
    do: public?({hi >>> 8, hi &&& 0xFF, lo >>> 8, lo &&& 0xFF})

  def public?({_, _, _, _} = address),
    do: not Enum.any?(@ipv4_blocked, &in_block?(address, &1, 8))

  def public?({_, _, _, _, _, _, _, _} = address),
    do: not Enum.any?(@ipv6_blocked, &in_block?(address, &1, 16))

  defp in_block?(address, {network, prefix}, bits) do
    size = tuple_size(address) * bits
    shift = size - prefix
    to_integer(address, bits) >>> shift == to_integer(network, bits) >>> shift
  end

  defp to_integer(address, bits) do
    address |> Tuple.to_list() |> Enum.reduce(0, fn part, acc -> (acc <<< bits) + part end)
  end

  defp get(url, config) do
    {:ok, _started} = Application.ensure_all_started([:inets, :ssl])

    http_options =
      [timeout: config.timeout_ms, connect_timeout: config.timeout_ms, autoredirect: false] ++
        ssl_options(url)

    request = {String.to_charlist(url), [{~c"accept", ~c"application/json"}]}

    case :httpc.request(:get, request, http_options, body_format: :binary) do
      {:ok, {{_version, 200, _reason}, headers, body}}
      when byte_size(body) <= config.max_body_bytes ->
        {:ok, body, headers}

      {:ok, {{_version, 200, _reason}, _headers, _body}} ->
        {:error, "the document is larger than #{config.max_body_bytes} bytes"}

      {:ok, {{_version, status, _reason}, _headers, _body}} ->
        {:error, "the document request returned HTTP #{status}"}

      {:error, _reason} ->
        {:error, "the document could not be fetched"}
    end
  end

  defp ssl_options(url) do
    if URI.parse(url).scheme == "https" do
      [
        ssl: [
          verify: :verify_peer,
          cacerts: :public_key.cacerts_get(),
          depth: 4,
          customize_hostname_check: [
            match_fun: :public_key.pkix_verify_hostname_match_fun(:https)
          ]
        ]
      ]
    else
      []
    end
  end

  defp decode(body) do
    case JSON.decode(body) do
      {:ok, %{} = document} -> {:ok, document}
      _other -> {:error, "the document is not a JSON object"}
    end
  end

  defp same_client_id(%{"client_id" => url}, url), do: :ok

  defp same_client_id(_document, _url),
    do: {:error, "the document's client_id does not equal its URL"}

  defp client(document) do
    case Client.from_metadata(document, :metadata_document) do
      {:ok, client} -> {:ok, client}
      {:error, _code, description} -> {:error, description}
    end
  end

  # max-age from Cache-Control, capped at :max_cache_ttl; no-store or
  # no-cache means the document is used for this request and not kept.
  defp ttl(headers, config) do
    directives =
      for {name, value} <- headers,
          String.downcase(to_string(name)) == "cache-control",
          directive <- value |> to_string() |> String.split(","),
          do: directive |> String.trim() |> String.downcase()

    cond do
      Enum.any?(directives, &(&1 in ["no-store", "no-cache"])) -> 0
      max_age = Enum.find_value(directives, &max_age/1) -> min(max_age, config.max_cache_ttl)
      true -> min(config.cache_ttl, config.max_cache_ttl)
    end
  end

  defp max_age("max-age=" <> seconds) do
    case Integer.parse(seconds) do
      {value, ""} when value >= 0 -> value
      _other -> nil
    end
  end

  defp max_age(_directive), do: nil
end
