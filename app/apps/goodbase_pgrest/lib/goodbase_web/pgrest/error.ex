defmodule GoodBase.PgRestWeb.Error do
  @moduledoc """
  PostgREST-shaped JSON error responses for Goodbase-layer failures
  (authentication, forbidden access, and rate limiting).

  Delegates to `PgRest.Responder.error/2` so status, JSON envelope (`code`,
  `details`, `hint`, `message`), `content-type`, and `proxy-status` match
  `PgRest` itself.
  """

  import Plug.Conn, only: [halt: 1]

  alias PgRest.{Error, Responder}

  @doc "Sends a PostgREST `Error` and halts the connection."
  @spec send_error(Plug.Conn.t(), Error.t()) :: Plug.Conn.t()
  def send_error(conn, %Error{} = error) do
    conn
    |> Responder.error(error)
    |> halt()
  end

  @doc "401 `PGRST302` when no `Authorization` header is present."
  @spec token_required(Plug.Conn.t()) :: Plug.Conn.t()
  def token_required(conn), do: send_error(conn, Error.token_required())

  @doc "401 `PGRST301` when the API key is malformed, invalid, revoked, or expired."
  @spec invalid_token(Plug.Conn.t(), String.t()) :: Plug.Conn.t()
  def invalid_token(conn, message \\ "Invalid API key") do
    send_error(conn, Error.invalid_token(:decode, message))
  end

  @doc "403 `42501` when the authenticated member lacks `api_keys:use`."
  @spec forbidden(Plug.Conn.t(), String.t()) :: Plug.Conn.t()
  def forbidden(conn, message \\ "Insufficient permissions") do
    send_error(conn, %Error{status: 403, code: "42501", message: message})
  end

  @doc """
  429 `PGRST429` formatter for `GoodBaseWeb.Plugs.RateLimit` (`format: {__MODULE__, :rate_limited}`).

  `GoodBaseWeb.Plugs.RateLimit` sets `retry-after` before calling this function
  and halts the connection afterwards.
  """
  @spec rate_limited(Plug.Conn.t(), pos_integer()) :: Plug.Conn.t()
  def rate_limited(conn, _retry_after_ms) do
    Responder.error(conn, %Error{
      status: 429,
      code: "PGRST429",
      message: "Too many requests. Please try again later."
    })
  end
end
