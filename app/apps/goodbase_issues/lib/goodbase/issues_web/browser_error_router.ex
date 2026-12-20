defmodule GoodBase.IssuesWeb.BrowserErrorRouter do
  @moduledoc """
  Plug router accepting same-origin browser JavaScript error beacons at
  `POST /report`.

  Enforces JSON content type, browser Fetch Metadata (`Sec-Fetch-Site` of
  `same-origin` or `same-site`), a per-IP `GoodBase.RateLimit` bucket
  (`:browser_errors_ip`, defaulting to 30 requests per minute), a 64 KB body
  cap, and resolves client IP through `GoodBaseWeb.ClientIP`. Always responds
  with beacon-safe `200` on `POST /report` so browser clients never retry or
  leak server state.
  """
  use Plug.Router

  alias GoodBase.Issues.{Config, Dispatcher}
  alias GoodBase.IssuesWeb.BrowserErrorMapper
  alias GoodBase.RateLimit
  alias GoodBaseWeb.ClientIP

  @max_body_bytes 65_536
  @read_timeout_ms 1_000
  @allowed_fetch_sites ["same-origin", "same-site"]
  @rate_limit_scale_ms 60_000
  @rate_limit_max 30

  plug :match
  plug :dispatch

  post "/report" do
    conn =
      if Config.browser_enabled?() and browser_report_request?(conn) do
        remote_ip = ClientIP.from_conn(conn)

        case RateLimit.check(:browser_errors_ip, remote_ip,
               scale: @rate_limit_scale_ms,
               limit: @rate_limit_max
             ) do
          {:allow, _count} ->
            {result, conn} = read_payload(conn)
            maybe_dispatch(result, conn, remote_ip)
            conn

          {:deny, _retry_after_ms} ->
            put_resp_header(conn, "connection", "close")
        end
      else
        conn
      end

    ok(conn)
  end

  match _ do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(404, ~s({"status":"not_found"}))
  end

  defp read_payload(conn) do
    case Plug.Conn.read_body(conn,
           length: @max_body_bytes,
           read_length: @max_body_bytes,
           read_timeout: @read_timeout_ms
         ) do
      {:ok, "", conn} ->
        {{:error, :empty_body}, conn}

      {:ok, body, conn} ->
        {Jason.decode(body), conn}

      {:more, _partial, conn} ->
        {{:error, :body_too_large}, put_resp_header(conn, "connection", "close")}

      {:error, reason} ->
        {{:error, reason}, put_resp_header(conn, "connection", "close")}
    end
  end

  defp browser_report_request?(conn) do
    json_content_type?(conn) and allowed_fetch_site?(conn)
  end

  defp json_content_type?(conn) do
    case first_req_header(conn, "content-type") do
      nil -> false
      content_type -> json_mime?(content_type)
    end
  end

  defp json_mime?(content_type) do
    type =
      content_type
      |> String.split(";", parts: 2)
      |> List.first()
      |> String.trim()
      |> String.downcase()

    type == "application/json" or String.ends_with?(type, "+json")
  end

  defp allowed_fetch_site?(conn) do
    first_req_header(conn, "sec-fetch-site") in @allowed_fetch_sites
  end

  defp maybe_dispatch({:ok, payload}, conn, remote_ip) when is_map(payload) do
    case BrowserErrorMapper.to_event(payload, request_metadata(conn, remote_ip)) do
      {:ok, event} -> Dispatcher.dispatch(event)
      {:error, _reason} -> :ok
    end
  end

  defp maybe_dispatch(_other, _conn, _remote_ip), do: :ok

  defp request_metadata(conn, remote_ip) do
    %{
      remote_ip: remote_ip,
      user_agent: first_req_header(conn, "user-agent"),
      request_id:
        first_resp_header(conn, "x-request-id") || first_req_header(conn, "x-request-id")
    }
  end

  defp first_req_header(conn, header), do: conn |> get_req_header(header) |> List.first()
  defp first_resp_header(conn, header), do: conn |> get_resp_header(header) |> List.first()

  defp ok(conn) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, ~s({"status":"ok"}))
  end
end
