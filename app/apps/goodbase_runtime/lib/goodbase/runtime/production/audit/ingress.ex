defmodule GoodBase.Runtime.Production.Audit.Ingress do
  @moduledoc """
  Scope to enabled Runtime routes after ApiAuth and rate limiting. Pass the
  route's fixed operation atom. Only a buffered response can release evidence.
  """

  @behaviour Plug
  import Plug.Conn
  alias GoodBase.Runtime.Production.Audit

  @impl true
  def init(operation), do: operation

  @impl true
  def call(conn, operation) do
    conn = put_resp_header(conn, "cache-control", "no-store")

    case Audit.start(operation) do
      {:ok, audit} ->
        conn
        |> put_private(:runtime_audit, audit)
        |> register_before_send(&finish(&1, audit))

      {:error, _} ->
        conn |> send_resp(503, "") |> halt()
    end
  end

  defp finish(%{state: :set} = conn, audit) do
    case Audit.before_send(audit, reason(conn.status)) do
      :released ->
        if IO.iodata_length(conn.resp_body) <= 65_536, do: conn, else: suppress(conn, 503)

      {:error, _} when conn.status in 400..499 ->
        suppress(conn, conn.status)

      result when result in [:ok, :blocked] and conn.status in 400..599 ->
        conn

      _ ->
        suppress(conn, 503)
    end
  end

  defp finish(_, audit) do
    Audit.before_send(audit, :invalid_request)
    raise "Runtime requires a buffered response"
  end

  defp suppress(conn, status) do
    conn = delete_resp_header(conn, "content-length")
    %{conn | status: status, resp_body: ""}
  end

  defp reason(401), do: :unauthenticated
  defp reason(403), do: :forbidden
  defp reason(404), do: :not_found
  defp reason(409), do: :incompatible_version
  defp reason(429), do: :rate_limited
  defp reason(status) when status in [408, 504], do: :deadline
  defp reason(status) when status in 400..499, do: :invalid_request
  defp reason(_), do: :store_unavailable
end
