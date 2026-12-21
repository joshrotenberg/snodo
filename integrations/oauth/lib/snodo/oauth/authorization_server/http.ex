defmodule Snodo.OAuth.AuthorizationServer.HTTP do
  @moduledoc false
  # Request and response helpers shared by the endpoints.

  alias Plug.Conn

  @doc "Sends a JSON body. Token-bearing responses pass `no_store: true`."
  @spec json(Conn.t(), pos_integer(), map(), keyword()) :: Conn.t()
  def json(conn, status, body, opts \\ []) do
    conn
    |> Conn.put_resp_content_type("application/json")
    |> no_store(Keyword.get(opts, :no_store, false))
    |> Conn.send_resp(status, JSON.encode!(body))
    |> Conn.halt()
  end

  @doc "Sends an OAuth error response (RFC 6749 section 5.2, RFC 7591 section 3.2.2)."
  @spec error(Conn.t(), pos_integer(), String.t(), String.t() | nil) :: Conn.t()
  def error(conn, status, code, description) do
    body = %{"error" => code}
    body = if description, do: Map.put(body, "error_description", description), else: body
    json(conn, status, body, no_store: true)
  end

  @doc "Answers a request with a method the endpoint does not serve."
  @spec method_not_allowed(Conn.t(), String.t()) :: Conn.t()
  def method_not_allowed(conn, allow) do
    conn
    |> Conn.put_resp_header("allow", allow)
    |> Conn.send_resp(405, "")
    |> Conn.halt()
  end

  @doc """
  An error page for an authorization request that cannot be redirected,
  because its client or redirect URI is not trusted (RFC 6749 section
  4.1.2.1).
  """
  @spec bad_request_page(Conn.t(), String.t()) :: Conn.t()
  def bad_request_page(conn, description) do
    conn
    |> Conn.put_resp_content_type("text/plain")
    |> no_store(true)
    |> Conn.send_resp(400, "Invalid authorization request: " <> description <> "\n")
    |> Conn.halt()
  end

  defp no_store(conn, true) do
    conn
    |> Conn.put_resp_header("cache-control", "no-store")
    |> Conn.put_resp_header("pragma", "no-cache")
  end

  defp no_store(conn, false), do: conn

  @doc """
  Reads an `application/x-www-form-urlencoded` body as a list of pairs, in
  order and with repeats, so the caller can refuse repeated parameters
  (RFC 6749 section 3.2). A body that `Plug.Parsers` already parsed is
  accepted as its params, which carry no repeats.
  """
  @spec read_form(Conn.t(), pos_integer()) ::
          {:ok, [{String.t(), String.t()}], Conn.t()} | {:error, String.t(), Conn.t()}
  def read_form(%Conn{body_params: %Conn.Unfetched{}} = conn, max_bytes) do
    if media_type(conn) == "application/x-www-form-urlencoded" do
      with {:ok, body, conn} <- read_body(conn, max_bytes),
           {:ok, pairs} <- decode_query(body) do
        {:ok, pairs, conn}
      else
        {:error, description} -> {:error, description, conn}
        {:error, description, conn} -> {:error, description, conn}
      end
    else
      {:error, "the body must be application/x-www-form-urlencoded", conn}
    end
  end

  def read_form(%Conn{body_params: %{} = params} = conn, _max_bytes) do
    pairs = for {key, value} <- params, is_binary(value), do: {key, value}
    {:ok, pairs, conn}
  end

  @doc "Reads a JSON object body."
  @spec read_json(Conn.t(), pos_integer()) ::
          {:ok, map(), Conn.t()} | {:error, String.t(), Conn.t()}
  def read_json(%Conn{body_params: %Conn.Unfetched{}} = conn, max_bytes) do
    if media_type(conn) == "application/json" do
      with {:ok, body, conn} <- read_body(conn, max_bytes), do: decode_object(body, conn)
    else
      {:error, "the body must be application/json", conn}
    end
  end

  def read_json(%Conn{body_params: %{} = params} = conn, _max_bytes), do: {:ok, params, conn}

  defp decode_object(body, conn) do
    case JSON.decode(body) do
      {:ok, %{} = map} -> {:ok, map, conn}
      _other -> {:error, "the body must be a JSON object", conn}
    end
  end

  defp read_body(conn, max_bytes) do
    # Leave room for adapters to consume the terminator of an exact-limit chunked body.
    read_limit = max_bytes + 1

    case Conn.read_body(conn, length: read_limit, read_length: min(read_limit, 65_536)) do
      {:ok, body, conn} when byte_size(body) <= max_bytes -> {:ok, body, conn}
      {result, _body, conn} when result in [:ok, :more] -> {:error, "the body is too large", conn}
      {:error, _reason} -> {:error, "the body could not be read", conn}
    end
  end

  @doc "Decodes a query string into pairs, refusing malformed percent escapes."
  @spec decode_query(String.t()) :: {:ok, [{String.t(), String.t()}]} | {:error, String.t()}
  def decode_query(query) do
    {:ok, query |> URI.query_decoder(:www_form) |> Enum.to_list()}
  rescue
    ArgumentError -> {:error, "malformed percent-encoding"}
  end

  @doc """
  Collapses pairs into a map, reporting the names that appear more than
  once. `multi` names may repeat and are collected into lists.
  """
  @spec params([{String.t(), String.t()}], [String.t()]) ::
          {%{optional(String.t()) => String.t() | [String.t()]}, [String.t()]}
  def params(pairs, multi \\ []) do
    {params, duplicates} =
      Enum.reduce(pairs, {%{}, []}, fn {key, value}, {params, duplicates} ->
        cond do
          key in multi -> {Map.update(params, key, [value], &(&1 ++ [value])), duplicates}
          Map.has_key?(params, key) -> {params, [key | duplicates]}
          true -> {Map.put(params, key, value), duplicates}
        end
      end)

    {params, duplicates |> Enum.uniq() |> Enum.reverse()}
  end

  defp media_type(conn) do
    case Conn.get_req_header(conn, "content-type") do
      [value | _rest] ->
        value |> String.split(";", parts: 2) |> hd() |> String.trim() |> String.downcase()

      [] ->
        nil
    end
  end
end
