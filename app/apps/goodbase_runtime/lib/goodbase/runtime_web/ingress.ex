defmodule GoodBase.RuntimeWeb.Ingress do
  @moduledoc """
  Limit and account for requests before parsing, content negotiation and authentication.
  Pin the published boot across the entire pipeline, even during a restart.
  """
  @behaviour Plug
  import Plug.Conn
  alias GoodBase.Runtime.Production.Audit.Admission
  alias GoodBase.Runtime.Production.Reads
  alias GoodBase.RuntimeWeb.{ApiRouter, Request}
  alias GoodBaseWeb.RouterRegistry

  @doc "Keep the endpoint plug configuration unchanged."
  @impl true
  @spec init(term()) :: term()
  def init(opts), do: opts

  @doc "Admit only an exact production route on the published boot."
  @impl true
  @spec call(Plug.Conn.t(), term()) :: Plug.Conn.t()
  def call(%{method: method} = conn, _) when method in ["GET", "HEAD"] do
    case RouterRegistry.route_info(ApiRouter, %{conn | method: "GET"}) do
      %{plug_opts: operation, path_params: path} -> enter(conn, operation, path)
      :error -> conn
    end
  end

  def call(conn, _), do: conn

  defp enter(conn, operation, path) do
    case Process.whereis(Reads) do
      nil ->
        conn |> put_resp_header("cache-control", "no-store") |> reject(404)

      pid ->
        conn = put_resp_header(conn, "cache-control", "no-store")

        if Admission.allow?(conn.remote_ip) do
          conn
          |> register_before_send(&account(&1, operation))
          |> prepare(pid, operation, path)
        else
          Admission.denied(operation, 429, false)
          reject(conn, 429)
        end
    end
  end

  defp account(%{private: %{runtime_audit: _}} = conn, _), do: conn

  defp account(conn, operation) do
    Admission.denied(operation, conn.status, true)

    if conn.status in 400..599 do
      conn
    else
      conn = delete_resp_header(conn, "content-length")
      %{conn | status: 503, resp_body: ""}
    end
  end

  defp prepare(conn, pid, operation, path) do
    case Request.parse(conn, operation, path) do
      {:ok, request, args} ->
        %{conn | query_string: ""}
        |> put_private(:runtime_read, {pid, request, args})
        |> Phoenix.Controller.accepts(["json"])

      {:error, status} ->
        reject(conn, status)
    end
  rescue
    Phoenix.NotAcceptableError -> reject(conn, 406)
  end

  defp reject(conn, status), do: conn |> send_resp(status, "") |> halt()
end
