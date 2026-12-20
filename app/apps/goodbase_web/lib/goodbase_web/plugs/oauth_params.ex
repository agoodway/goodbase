defmodule GoodBaseWeb.Plugs.OauthParams do
  @moduledoc """
  Removes the request parameters that an OAuth endpoint does not use, before
  the OAuth library reads them. RFC 6749 says to ignore unknown parameters. The
  library instead picks the kind of request from them, and fails on a kind the
  endpoint does not expect. The crash report then shows the request, with the
  client's secret.

  Options: `:drop`, names to remove besides those no endpoint uses.

    * `request` and `request_uri` belong to the authorize endpoint. The library
      would fetch the URI for a caller nobody has authenticated.
    * JWT client assertions are not supported.
    * A value that is not a string has no meaning in any of these requests.
      Neither has one with a NUL byte, which the database refuses.

  A body no parser read, such as `text/plain`, counts as empty.
  """
  @behaviour Plug

  @unused ~w(request request_uri response_type client_assertion client_assertion_type
    client_authentication)

  @impl Plug
  def init(opts), do: @unused ++ Keyword.get(opts, :drop, [])

  @impl Plug
  def call(conn, drop) do
    %{
      conn
      | params: clean(conn.params, drop),
        query_params: clean(conn.query_params, drop),
        body_params: clean(conn.body_params, drop)
    }
  end

  defp clean(%Plug.Conn.Unfetched{}, _drop), do: %{}

  defp clean(params, drop) do
    for {name, value} <- params,
        is_binary(value),
        name not in drop,
        not String.contains?(value, <<0>>),
        into: %{},
        do: {name, value}
  end
end
