defmodule GoodBase.PaymentsWeb.Admin.AccountBillingComponent do
  @moduledoc """
  Superadmin account section LiveComponent for `/admin/accounts/:id`.

  Register via:

      config :goodbase_web, :admin_account_sections,
        billing: [label: "Billing", component: GoodBase.PaymentsWeb.Admin.AccountBillingComponent]
  """
  use GoodBase.PaymentsWeb, :live_component

  alias GoodBase.Payments.{Queries, Sync}

  @impl true
  def update(assigns, socket) do
    summary = Queries.account_billing_summary(assigns.account.id)

    {:ok,
     socket
     |> assign(assigns)
     |> assign(summary: summary, syncing: false)}
  end

  @impl true
  def handle_event("resync", _params, socket) do
    account = socket.assigns.account

    case Sync.resync_account(account.id) do
      {:ok, _result} ->
        send(self(), {:account_section_flash, :info, "Synced billing state from Stripe."})
        summary = Queries.account_billing_summary(account.id)
        {:noreply, assign(socket, summary: summary, syncing: false)}

      {:error, :no_customer} ->
        send(
          self(),
          {:account_section_flash, :error, "This account has no Stripe customer yet."}
        )

        {:noreply, assign(socket, syncing: false)}

      {:error, reason} ->
        send(
          self(),
          {:account_section_flash, :error, "Stripe resync failed: #{inspect(reason)}"}
        )

        {:noreply, assign(socket, syncing: false)}
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div id="admin-account-billing" class="space-y-4">
      <.panel title="Stripe billing" icon="hero-credit-card">
        <:actions>
          <.button
            id="admin-billing-resync-btn"
            variant="outline"
            size="sm"
            phx-click="resync"
            phx-target={@myself}
            disabled={is_nil(@summary.customer)}
          >
            Resync from Stripe
          </.button>
        </:actions>

        <.list>
          <:item title="Stripe customer">
            <%= if @summary.customer do %>
              <.tag>{@summary.customer.provider_customer_id}</.tag>
            <% else %>
              <span class="text-muted">Not provisioned</span>
            <% end %>
          </:item>
          <:item title="Subscription status">
            <.status_badge kind={status_kind(@summary.status)} dot>
              {status_label(@summary.status)}
            </.status_badge>
          </:item>
          <:item title="Plan">
            {if @summary.subscription && @summary.subscription.plan_key,
              do: @summary.subscription.plan_key,
              else: "None"}
          </:item>
          <:item title="Assigned profile">
            <.tag :if={@summary.assigned_profile}>{@summary.assigned_profile}</.tag>
            <span :if={is_nil(@summary.assigned_profile)} class="text-muted">Default</span>
          </:item>
          <:item title="Currency">
            {display_currency(@summary)}
          </:item>
          <:item title="Active seats">
            {@summary.seat_count}
          </:item>
          <:item title="Last synced">
            {format_timestamp(@summary.subscription && @summary.subscription.synced_at)}
          </:item>
        </.list>
      </.panel>
    </div>
    """
  end

  defp status_kind(status) when status in [:active, :trialing], do: "primary"
  defp status_kind(status) when status in [:past_due, :unpaid], do: "error"
  defp status_kind(_status), do: "neutral"

  defp status_label(:none), do: "No subscription"
  defp status_label(:past_due), do: "Past due"
  defp status_label(status), do: status |> Atom.to_string() |> String.capitalize()

  defp display_currency(%{subscription: %{currency: c}}) when is_binary(c), do: String.upcase(c)
  defp display_currency(%{customer: %{currency: c}}) when is_binary(c), do: String.upcase(c)
  defp display_currency(_), do: "—"

  defp format_timestamp(nil), do: "Never"
  defp format_timestamp(%DateTime{} = dt), do: Calendar.strftime(dt, "%Y-%m-%d %H:%M UTC")
end
