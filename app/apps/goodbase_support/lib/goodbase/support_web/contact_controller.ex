defmodule GoodBase.SupportWeb.ContactController do
  @moduledoc """
  Optional anonymous JSON intake. Enable in user config with:

      config :goodbase_web, :pre_parser_plugs,
        contact: {GoodBase.SupportWeb.ContactController, [origins: ["https://www.example.org"]]}
  """
  @behaviour Plug
  import Plug.Conn
  alias GoodBase.Support.Contact
  alias GoodBaseWeb.ClientIP
  alias Plug.Conn.Utils

  @max_bytes 131_072

  @impl Plug
  def init(opts), do: Keyword.get(opts, :origins, [])

  @impl Plug
  def call(%{method: "POST", request_path: "/support/contact"} = conn, origins) do
    case get_req_header(conn, "origin") do
      _ when origins == [] -> respond(conn, 503)
      [origin] -> if origin in origins, do: accept(conn), else: respond(conn, 403)
      _ -> respond(conn, 403)
    end
  end

  def call(conn, _), do: conn

  defp accept(conn) do
    ip = ClientIP.from_conn(conn)

    with {:allow, _} <- GoodBase.RateLimit.check(:support_contact, ip, scale: 60_000, limit: 30),
         [type] <- get_req_header(conn, "content-type"),
         {:ok, "application", "json", _} <- Utils.media_type(type),
         [key] when byte_size(key) == 36 <- get_req_header(conn, "idempotency-key"),
         {:ok, uuid} <- Ecto.UUID.dump(key),
         {:ok, raw, conn} when byte_size(raw) <= @max_bytes <- read_body(conn, length: @max_bytes),
         {:ok, body} <- Jason.decode(raw) do
      respond(conn, status(Contact.submit(uuid, body, ip)))
    else
      {:deny, _} -> respond(conn, 429)
      _ -> respond(conn, 422)
    end
  end

  defp status(:ok), do: 201
  defp status({:error, :invalid}), do: 422
  defp status({:error, :conflict}), do: 409
  defp status({:error, :rate_limited}), do: 429
  defp status({:error, _}), do: 503

  defp respond(conn, status) do
    conn |> put_status(status) |> Phoenix.Controller.json(%{ok: status == 201}) |> halt()
  end
end
