defmodule GoodBase.AnalyticsWeb.AccountLive do
  @moduledoc """
  An account's analytics, for members who hold `analytics:view`: the report
  on the account's workspace, which holds what its members do on its pages.

  It leaves out sources, since members arrive from inside the app, and
  engagement, since the account's copy records no engagement pings.
  """
  use GoodBaseWeb, :live_view

  alias GoodBase.AnalyticsWeb.Report

  on_mount({GoodBaseWeb.UserAuth, {:require_permission, "analytics:view"}})

  @sections [:entry_pages, :devices, :countries, :events]

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     assign(socket,
       page_title: "Analytics",
       active_nav: :analytics,
       breadcrumbs: [%{label: "Analytics"}]
     )}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div id="account-analytics-page" class="space-y-6">
      <.header icon="hero-chart-bar">
      Analytics
      <:subtitle>What members of {@current_scope.account.name} do in the app.</:subtitle>
    </.header>
    <.live_component
      module={Report}
      id="analytics-report"
      workspace_id={@current_scope.account.id}
      sections={sections()}
    />
    </div>
    """
  end

  defp sections, do: @sections
end
