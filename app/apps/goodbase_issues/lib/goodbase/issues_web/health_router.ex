defmodule GoodBase.IssuesWeb.HealthRouter do
  @moduledoc """
  Mountable Plug router exposing a local `GET /health` endpoint that validates
  `GoodBase.Issues` configuration without making any network calls.

  Returns `200` when local storage is enabled or GoodIssues Cloud forwarding is
  enabled and configured; otherwise returns `503`. Mount behind internal routing
  or opt in via `GoodBase.IssuesWeb.Plugs.HealthForward` in `:pre_parser_plugs`.
  """

  use Plug.Router

  alias GoodBase.Issues.Config

  plug :match
  plug :dispatch

  get "/health" do
    local_enabled = Config.local_enabled?()
    cloud_enabled = Application.get_env(:goodbase_issues, :cloud_enabled, true) == true
    cloud_configured = Config.cloud_configured?()

    {status_code, status_text} =
      if local_enabled or cloud_configured do
        {200, "ok"}
      else
        {503, "error"}
      end

    body = %{
      status: status_text,
      details: %{
        local_enabled: local_enabled,
        cloud_enabled: cloud_enabled,
        cloud_configured: cloud_configured
      }
    }

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status_code, Jason.encode!(body))
  end

  match _ do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(404, ~s({"status":"not_found"}))
  end
end
