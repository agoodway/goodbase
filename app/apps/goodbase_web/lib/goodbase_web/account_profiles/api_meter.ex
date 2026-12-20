defmodule GoodBaseWeb.AccountProfiles.ApiMeter do
  @moduledoc "Counts each permitted API dispatch once. Profile and quota inspection remain free."
  import Plug.Conn
  alias GoodBase.Usage
  @key "usage.api"
  @free ~w(/api/v1/account/profile /api/v1/account/usage /api/v1/account/openapi)

  @doc "Consume one authorized attempt or halt with quota details."
  def charge(%{request_path: path, method: "GET"} = conn, _) when path in @free, do: conn

  def charge(conn, at) do
    id = conn.assigns.current_scope.account.id

    case Usage.dispatch(id, @key, at) do
      {:ok, _} ->
        conn

      {:error, :limit_exceeded} ->
        {:ok, status} = Usage.status(id, @key, at)

        conn
        |> put_status(429)
        |> put_resp_header("cache-control", "private, no-store")
        |> Phoenix.Controller.json(%{
          errors: %{
            detail: "API request limit exceeded",
            code: "limit_exceeded",
            reset: status.reset
          }
        })
        |> halt()

      {:error, _} ->
        conn
        |> put_status(503)
        |> Phoenix.Controller.json(%{errors: %{detail: "Usage unavailable"}})
        |> halt()
    end
  end
end
