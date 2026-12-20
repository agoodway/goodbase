defmodule GoodBaseWeb.Oauth.ErrorResponse do
  @moduledoc "The error replies that the token, revoke and introspect endpoints share."

  import Phoenix.Controller, only: [json: 2]
  import Plug.Conn

  alias Boruta.Oauth.Error

  @typedoc "An error whose name or status the library's own type may not know."
  @type error :: %Error{error: atom(), status: atom(), error_description: String.t()}

  @doc "Answers with an OAuth error. A 401 also names the scheme a client may use."
  @spec render(Plug.Conn.t(), error()) :: Plug.Conn.t()
  def render(conn, %Error{status: status, error: error, error_description: description}) do
    conn = put_status(conn, status)

    conn =
      if conn.status == 401,
        do: put_resp_header(conn, "www-authenticate", ~s(Basic realm="oauth")),
        else: conn

    json(conn, %{"error" => error, "error_description" => description})
  end

  @doc "A client that does not exist, or did not prove who it is."
  @spec invalid_client() :: error()
  def invalid_client do
    %Error{
      status: :unauthorized,
      error: :invalid_client,
      error_description: "Invalid client_id or client_secret."
    }
  end

  @doc "A failing database, which says nothing about the client or the token."
  @spec unavailable() :: error()
  def unavailable do
    %Error{
      status: :service_unavailable,
      error: :temporarily_unavailable,
      error_description: "The authorization server cannot answer now. Try again later."
    }
  end
end
