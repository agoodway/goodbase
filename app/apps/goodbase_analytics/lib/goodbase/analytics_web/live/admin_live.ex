defmodule GoodBase.AnalyticsWeb.AdminLive do
  @moduledoc """
  Analytics for the whole app, for superadmins: the report on the app
  workspace, which holds every visit to the app's pages.
  """
  use GoodBaseWeb, :live_view

  alias GoodBase.Analytics
  alias GoodBase.AnalyticsWeb.Report

  @impl true
  def mount(_params, _session, socket) do
    {:ok, assign(socket, page_title: "Analytics", workspace_id: Analytics.app_workspace_id())}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.admin flash={@flash} current_scope={@current_scope} title="Analytics" active={:analytics}>
      <.live_component module={Report} id="analytics-report" workspace_id={@workspace_id} />
    </Layouts.admin>
    """
  end
end
