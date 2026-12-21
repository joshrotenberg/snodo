defmodule Snodo.OAuth.AuthorizationServer.BrowserBinding do
  @moduledoc false

  alias Plug.Conn
  alias Snodo.OAuth.AuthorizationServer.AuthorizationRequest
  alias Snodo.OAuth.AuthorizationServer.Secret

  @default_max_pending 16

  @spec default_max_pending() :: pos_integer()
  def default_max_pending, do: @default_max_pending

  @spec issue(Conn.t(), map(), String.t(), pos_integer()) ::
          {:ok, Conn.t(), String.t(), String.t()} | {:error, :too_many_pending}
  def issue(conn, cookie, request_key, ttl) do
    conn = Conn.fetch_cookies(conn)
    prefix = cookie.name <> "_"
    limit = Map.get(cookie, :max_pending, @default_max_pending)

    pending = Enum.count(conn.req_cookies, fn {name, _value} -> binding_cookie?(name, prefix) end)

    if pending < limit do
      name = prefix <> request_key
      nonce = Secret.generate()
      opts = Keyword.put(cookie_options(cookie), :max_age, ttl)
      {:ok, Conn.put_resp_cookie(conn, name, nonce, opts), name, Secret.hash(nonce)}
    else
      {:error, :too_many_pending}
    end
  end

  defp binding_cookie?(name, prefix) do
    with ["", <<key::binary-size(43)>>] <- :binary.split(name, prefix),
         {:ok, <<_::binary-size(32)>> = digest} <- Base.url_decode64(key, padding: false) do
      Base.url_encode64(digest, padding: false) == key
    else
      _other -> false
    end
  end

  @spec confirm(Conn.t(), map(), AuthorizationRequest.t()) ::
          {:ok, Conn.t()} | {:error, :browser_mismatch}
  def confirm(conn, cookie, %AuthorizationRequest{} = pending) do
    conn = Conn.fetch_cookies(conn)
    name = Map.get(pending, :browser_cookie)

    if Secret.matches?(nonce(conn, name || cookie.name), pending.browser_hash),
      do: {:ok, expire(conn, cookie, name)},
      else: {:error, :browser_mismatch}
  end

  # Approval inside the consent callback can use the cookie on the
  # authorization response before the browser has received it.
  defp nonce(conn, name) do
    case conn.resp_cookies do
      %{^name => %{value: value}} -> value
      _none -> conn.req_cookies[name]
    end
  end

  # Pending requests from before per-request cookies share the original
  # cookie name. Leave that cookie available to the other pending requests.
  defp expire(conn, _cookie, nil), do: conn
  defp expire(conn, cookie, name), do: Conn.delete_resp_cookie(conn, name, cookie_options(cookie))

  defp cookie_options(cookie),
    do: [http_only: true, secure: cookie.secure, same_site: "Lax", path: "/"]
end
