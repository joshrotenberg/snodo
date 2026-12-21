defmodule Snodo.OAuth.AuthorizationServer.ClientMetadataDocument do
  @moduledoc false
  # Fetches and validates a client ID metadata document. The client ID is
  # an https URL with a path; the document at it is a JSON object whose
  # client_id equals the URL. Before fetching, every address the host
  # resolves to must be public, unless the configuration allows private
  # addresses (tests). The connection uses one of those addresses and
  # keeps the URL's host for TLS verification. Redirects are not followed.

  import Bitwise

  alias Mint.HTTP1
  alias Snodo.OAuth.AuthorizationServer.Client

  @loopback ["localhost", "127.0.0.1", "::1"]
  @fetch_error {:error, "the document could not be fetched"}

  @spec fetch(String.t(), map()) :: {:ok, Client.t(), non_neg_integer()} | {:error, String.t()}
  def fetch(url, config) do
    with {:ok, uri} <- check_url(url, config),
         {:ok, body, headers} <- fetch_document(uri, config),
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

  defp check_scheme(%URI{port: port}, _config) when is_integer(port) and port not in 1..65_535,
    do: {:error, "the URL must use a valid TCP port"}

  defp check_scheme(%URI{scheme: "https"} = uri, _config), do: {:ok, uri}

  defp check_scheme(%URI{scheme: "http", host: host} = uri, %{allow_private_addresses: true})
       when host in @loopback,
       do: {:ok, uri}

  defp check_scheme(%URI{}, _config), do: {:error, "the URL must use https"}

  defp dot_segment?(path), do: path |> String.split("/") |> Enum.any?(&(&1 in [".", ".."]))

  defp resolve_addresses(host, config) do
    addresses = addresses(host)

    cond do
      addresses == [] -> {:error, "the host does not resolve"}
      config.allow_private_addresses -> {:ok, addresses}
      Enum.all?(addresses, &public?/1) -> {:ok, addresses}
      true -> {:error, "the host resolves to a non-public address"}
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

  defp fetch_document(uri, config) do
    # The socket belongs to this task so a single deadline covers DNS,
    # connecting, TLS negotiation, sending the request, and reading the body.
    deadline = System.monotonic_time(:millisecond) + config.timeout_ms

    task =
      Task.async(fn ->
        with {:ok, addresses} <- resolve_addresses(uri.host, config) do
          get(uri, addresses, config, deadline)
        end
      end)

    case Task.yield(task, max(0, deadline - System.monotonic_time(:millisecond))) do
      {:ok, result} ->
        result

      {:exit, _reason} ->
        @fetch_error

      nil ->
        _result = Task.shutdown(task, :brutal_kill)
        @fetch_error
    end
  end

  defp get(uri, addresses, config, deadline) do
    target = URI.to_string(%URI{path: uri.path, query: uri.query})
    headers = [{"accept", "application/json"}]
    response = %{headers: nil, body: [], remaining: config.max_body_bytes, status: nil}

    with {:ok, transport} <- transport(uri.scheme),
         {:ok, conn} <- connect(uri, addresses, transport, deadline, []) do
      try do
        case HTTP1.request(conn, "GET", target, headers, nil) do
          {:ok, conn, _ref} -> receive_document(conn, config.timeout_ms, response)
          {:error, _conn, _reason} -> @fetch_error
        end
      after
        {:ok, _closed} = HTTP1.close(conn)
      end
    end
    |> case do
      {:error, :too_large} ->
        {:error, "the document is larger than #{config.max_body_bytes} bytes"}

      result ->
        result
    end
  end

  # Revisit candidates that timed out while sharing the deadline if no
  # alternative connected and there is still time left.
  defp connect(uri, [], transport, deadline, [_address | _rest] = timed_out),
    do: connect(uri, Enum.reverse(timed_out), transport, deadline, :retry)

  defp connect(_uri, [], _transport, _deadline, _timed_out), do: @fetch_error

  defp connect(uri, [address | rest], {scheme, tls} = transport, deadline, timed_out) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining <= 0 do
      @fetch_error
    else
      timeout = connect_timeout(remaining, rest, timed_out)

      options = [
        hostname: uri.host,
        mode: :passive,
        transport_opts: [timeout: timeout, send_timeout: remaining] ++ tls
      ]

      case HTTP1.connect(scheme, address, uri.port, options) do
        {:ok, _conn} = result ->
          result

        {:error, %Mint.TransportError{reason: :timeout}} when is_list(timed_out) ->
          connect(uri, rest, transport, deadline, [address | timed_out])

        {:error, _reason} ->
          connect(uri, rest, transport, deadline, timed_out)
      end
    end
  end

  defp connect_timeout(remaining, [], timed_out) when timed_out in [[], :retry], do: remaining

  # TCP connect and TLS negotiation can each use the timeout. Reserve a
  # share of the deadline for another address when one is available.
  defp connect_timeout(remaining, _rest, _timed_out), do: max(1, div(remaining, 3))

  defp transport("http"), do: {:ok, {:http, []}}

  defp transport("https") do
    {:ok, {:https, [cacerts: :public_key.cacerts_get(), versions: [:"tlsv1.3", :"tlsv1.2"]]}}
  rescue
    # OTP's trust-store loaders can raise while reading files or starting
    # an OS tool. Fail the lookup without dropping certificate verification.
    _error -> @fetch_error
  end

  defp receive_document(conn, timeout, response) do
    case HTTP1.recv(conn, 0, timeout) do
      {:ok, conn, events} ->
        case Enum.reduce_while(events, response, &receive_event/2) do
          %{} = response -> receive_document(conn, timeout, response)
          result -> result
        end

      {:error, _conn, _reason, _events} ->
        @fetch_error
    end
  end

  defp receive_event({:status, _ref, 200}, response), do: {:cont, %{response | status: 200}}

  defp receive_event({:status, _ref, status}, response) when status in 100..199 and status != 101,
    do: {:cont, response}

  defp receive_event({:status, _ref, status}, _response),
    do: {:halt, {:error, "the document request returned HTTP #{status}"}}

  defp receive_event({:headers, _ref, headers}, %{status: 200, headers: nil} = response),
    do: {:cont, %{response | headers: headers}}

  defp receive_event({:data, _ref, data}, %{remaining: remaining} = response)
       when byte_size(data) <= remaining do
    {:cont, %{response | remaining: remaining - byte_size(data), body: [data | response.body]}}
  end

  defp receive_event({:data, _ref, _data}, _response), do: {:halt, {:error, :too_large}}

  defp receive_event({:done, _ref}, %{status: 200, headers: headers, body: chunks}),
    do: {:halt, {:ok, IO.iodata_to_binary(Enum.reverse(chunks)), headers || []}}

  defp receive_event({:error, _ref, _reason}, _response), do: {:halt, @fetch_error}

  defp receive_event(_event, response), do: {:cont, response}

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
