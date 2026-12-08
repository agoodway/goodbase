defmodule GoodBaseWeb.Plugs.CacheBody do
  @moduledoc """
  `Plug.Parsers` body reader that caps and keeps the raw body of
  `POST /oauth/register`.

  Dynamic client registration is open to anonymous callers, so its body is
  limited to `dcr_body_limit` bytes instead of the parser default. The raw body
  is stored in `conn.assigns.raw_body` for `GoodBase.Oauth.Registration`,
  which rejects one over the limit. Every other request is read unchanged.
  """

  @doc "Reads the request body. See the module documentation."
  @spec read_body(Plug.Conn.t(), keyword()) ::
          {:ok, binary(), Plug.Conn.t()} | {:more, binary(), Plug.Conn.t()} | {:error, term()}
  def read_body(%Plug.Conn{method: "POST", path_info: ["oauth", "register"]} = conn, opts) do
    limit = dcr_body_limit()

    # One byte over the limit is enough to tell an oversized body apart.
    case Plug.Conn.read_body(conn, Keyword.put(opts, :length, limit + 1)) do
      {:ok, body, conn} -> {:ok, body, Plug.Conn.assign(conn, :raw_body, body)}
      {:more, body, conn} -> {:ok, "{}", Plug.Conn.assign(conn, :raw_body, body)}
      {:error, _reason} = error -> error
    end
  end

  def read_body(conn, opts), do: Plug.Conn.read_body(conn, opts)

  defp dcr_body_limit do
    :goodbase |> Application.fetch_env!(GoodBase.Oauth) |> Keyword.get(:dcr_body_limit, 16_384)
  end
end
