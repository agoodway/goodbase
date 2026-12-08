defmodule GoodBaseWeb.Plugs.OauthBasicCredentials do
  @moduledoc """
  Percent-decodes HTTP Basic client credentials before Boruta reads them.

  RFC 6749 section 2.3.1 requires `client_id` and `client_secret` to be
  application/x-www-form-urlencoded inside the Basic userinfo. Boruta compares
  the raw decoded pair, so a secret containing `+`, `/`, or `=` fails when the
  caller follows the RFC. ExMCP does, on the MCP resource-server introspection
  call.
  """

  @behaviour Plug

  import Plug.Conn

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(conn, _opts) do
    case get_req_header(conn, "authorization") do
      ["Basic " <> encoded] -> rewrite_basic(conn, encoded)
      _other -> conn
    end
  end

  defp rewrite_basic(conn, encoded) do
    with {:ok, decoded} <- Base.decode64(encoded),
         [username, password] <- String.split(decoded, ":", parts: 2) do
      userinfo = URI.decode_www_form(username) <> ":" <> URI.decode_www_form(password)
      put_req_header(conn, "authorization", "Basic " <> Base.encode64(userinfo))
    else
      _invalid -> conn
    end
  end
end
