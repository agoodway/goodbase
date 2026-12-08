defmodule GoodBaseWeb.Oauth.RegisterController do
  @moduledoc """
  RFC 7591 Dynamic Client Registration for MCP clients.
  """

  use GoodBaseWeb, :controller

  alias GoodBase.Oauth

  @doc "Registers a public PKCE client."
  def register(conn, params) do
    case Oauth.register_dynamic_client(params,
           conn: conn,
           client_ip: conn |> GoodBaseWeb.ClientIP.resolve() |> GoodBaseWeb.ClientIP.to_string()
         ) do
      {:ok, client} ->
        conn
        |> put_status(:created)
        |> json(Oauth.client_registration_response(client))

      {:error, :rate_limited, description} ->
        conn
        |> put_status(:too_many_requests)
        |> json(%{"error" => "rate_limited", "error_description" => description})

      {:error, error, description} ->
        conn
        |> put_status(:bad_request)
        |> json(%{"error" => to_string(error), "error_description" => description})
    end
  end

  @doc "CORS preflight for dynamic client registration."
  def options(conn, _params) do
    send_resp(conn, 200, "")
  end
end
