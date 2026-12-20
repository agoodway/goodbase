defmodule GoodBaseWeb.DashboardLive do
  @moduledoc """
  The account dashboard: the signed-in user's home page for one account.

  A user app replaces it with `config :goodbase_web, :dashboard_home,
  MyAppWeb.HomeLive` (see `GoodBaseWeb.Router`).
  """
  use GoodBaseWeb, :live_view

  alias GoodBase.Accounts.Scope
  alias GoodBase.Authorization

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     assign(socket,
       page_title: "Dashboard",
       active_nav: :dashboard,
       breadcrumbs: [%{label: "Dashboard"}],
       me_url: url(~p"/api/v1/me")
     )}
  end

  @impl true
  def render(assigns) do
    assigns =
      assign(assigns,
        services_path: ~p"/dashboard/accounts/#{assigns.current_account.slug}/service-accounts",
        can_view_services?:
          not Scope.impersonating?(assigns.current_scope) and
            Authorization.can?(assigns.current_scope, "service_accounts:view")
      )

    ~H"""
    <div id="dashboard" class="space-y-4 lg:space-y-6">
      <.header icon="hero-squares-2x2">
        <span id="dashboard-account-name">{@current_account.name}</span>
        <:subtitle><code>{@current_account.slug}</code></:subtitle>
        <:actions :if={@can_view_services?}>
          <.button
            id="dashboard-service-accounts"
            navigate={@services_path}
            variant="primary"
            size="sm"
            icon="hero-cpu-chip"
          >
            Service accounts
          </.button>
        </:actions>
      </.header>

      <div class="grid items-start gap-4 lg:grid-cols-3 lg:gap-6">
        <.panel
          id="get-started"
          title="Make your first API call"
          icon="hero-command-line"
          class="lg:col-span-2"
        >
          <.steps>
            <:step title="Create a service account and a key">
              A service account calls the API with its own permissions, within this account.
              <.text_link
                :if={@can_view_services?}
                id="get-started-service-accounts"
                navigate={@services_path}
              >
                Go to service accounts
              </.text_link>
            </:step>
            <:step title="Check that the key works">
              This returns the service account and account the key belongs to.
              <.code_block>
                <:line>curl -H "Authorization: Bearer $API_KEY" {@me_url}</:line>
              </.code_block>
            </:step>
            <:step title="Browse the endpoints">
              The API reference lists every endpoint and lets you try requests.
              <.text_link href={~p"/api/v1/docs"}>Open the API reference</.text_link>
            </:step>
          </.steps>
        </.panel>

        <.panel id="account-details" title="Account" icon="hero-building-office">
          <.list>
            <:item title="Name">{@current_account.name}</:item>
            <:item title="Slug"><code>{@current_account.slug}</code></:item>
            <:item title="ID"><code>{@current_account.id}</code></:item>
            <:item title="Time zone"><code>{@current_account.time_zone}</code></:item>
            <:item title="Signed in as">{@current_scope.user.email}</:item>
          </.list>
        </.panel>
      </div>
    </div>
    """
  end
end
