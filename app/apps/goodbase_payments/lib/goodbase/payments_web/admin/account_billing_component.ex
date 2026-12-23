defmodule GoodBase.PaymentsWeb.Admin.AccountBillingComponent do
  @moduledoc """
  Superadmin account section LiveComponent for `/admin/accounts/:id`.

  Register via:

      config :goodbase_web, :admin_account_sections,
        billing: [label: "Billing", component: GoodBase.PaymentsWeb.Admin.AccountBillingComponent]
  """
  use GoodBase.PaymentsWeb, :live_component

  alias GoodBase.FeatureFlags
  alias GoodBase.Payments.{Credits, Queries, Sync}

  require Logger

  @impl true
  def update(assigns, socket) do
    summary = Queries.account_billing_summary(assigns.account.id)
    scope = assigns[:current_scope]
    can_adjust_credits? = authorize_superadmin?(scope)

    {:ok,
     socket
     |> assign(assigns)
     |> assign(
       summary: summary,
       syncing: false,
       can_adjust_credits?: can_adjust_credits?,
       credit_form: to_form(%{"delta" => "", "reason" => ""}, as: :credit_adjustment)
     )}
  end

  @impl true
  def handle_event("resync", _params, socket) do
    scope = socket.assigns[:current_scope]
    account = socket.assigns.account

    if authorize_superadmin?(scope) do
      do_resync(socket, account)
    else
      send(self(), {:account_section_flash, :error, "Superadmin access required."})
      {:noreply, assign(socket, syncing: false, can_adjust_credits?: false)}
    end
  end

  def handle_event("adjust_credits", %{"credit_adjustment" => params}, socket) do
    scope = socket.assigns[:current_scope]
    account = socket.assigns.account

    if authorize_superadmin?(scope) do
      apply_admin_credit_adjustment(socket, scope, account, params)
    else
      send(self(), {:account_section_flash, :error, "Superadmin access required."})
      {:noreply, assign(socket, can_adjust_credits?: false)}
    end
  end

  defp do_resync(socket, account) do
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

      {:error, :permanent, reason} ->
        Logger.error(
          "Admin Stripe resync permanent error account_id=#{account.id} reason=#{inspect(reason)}"
        )

        send(
          self(),
          {:account_section_flash, :error,
           "Stripe resync failed with a configuration error: #{format_resync_reason(reason)}"}
        )

        {:noreply, assign(socket, syncing: false)}

      {:error, reason} ->
        send(
          self(),
          {:account_section_flash, :error,
           "Stripe resync failed: #{format_resync_reason(reason)}"}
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
          <:item title="Credit balance">
            <span id="admin-billing-credit-balance" class="font-mono">
              {@summary.credits.balance}
            </span>
          </:item>
          <:item title="One-time orders">
            <span class="font-mono">{length(@summary.orders)}</span>
          </:item>
          <:item title="Last synced">
            {format_timestamp(@summary.subscription && @summary.subscription.synced_at)}
          </:item>
        </.list>
      </.panel>

      <.panel :if={@can_adjust_credits?} title="Adjust credits" icon="hero-bolt">
        <.form
          for={@credit_form}
          id="admin-credit-adjust-form"
          phx-submit="adjust_credits"
          phx-target={@myself}
          class="grid gap-3 sm:grid-cols-[10rem_minmax(0,1fr)_auto] sm:items-end"
        >
          <.input
            field={@credit_form[:delta]}
            type="number"
            label="Delta (+/-)"
            placeholder="500"
            required
          />
          <.input
            field={@credit_form[:reason]}
            type="text"
            label="Reason"
            placeholder="Support credit grant"
            required
          />
          <div class="mb-4">
            <.button id="admin-credit-adjust-btn" type="submit" variant="primary">
              Apply adjustment
            </.button>
          </div>
        </.form>
      </.panel>
    </div>
    """
  end

  defp apply_admin_credit_adjustment(socket, scope, account, params) do
    reason = params |> Map.get("reason", "") |> String.trim()

    with {:ok, delta} <- parse_non_zero_int(Map.get(params, "delta", "")),
         true <- reason != "" || {:error, :missing_reason},
         key <- "admin:#{Ecto.UUID.generate()}",
         {:ok, %{balance: new_balance}} <-
           Credits.adjust(account.id, delta, key,
             kind: :adjustment,
             actor: scope,
             description: reason
           ) do
      send(
        self(),
        {:account_section_flash, :info,
         "Adjusted credits by #{delta}. New balance: #{new_balance}."}
      )

      {:noreply,
       assign(socket,
         summary: Queries.account_billing_summary(account.id),
         credit_form: to_form(%{"delta" => "", "reason" => ""}, as: :credit_adjustment)
       )}
    else
      {:error, :missing_reason} ->
        send(
          self(),
          {:account_section_flash, :error, "Enter a reason for the credit adjustment."}
        )

        {:noreply, socket}

      {:error, :invalid_delta} ->
        send(
          self(),
          {:account_section_flash, :error, "Enter a non-zero whole number of credits."}
        )

        {:noreply, socket}

      {:error, reason} ->
        send(
          self(),
          {:account_section_flash, :error, "Credit adjustment failed: #{inspect(reason)}"}
        )

        {:noreply, socket}
    end
  end

  defp parse_non_zero_int(raw) when is_binary(raw) do
    case Integer.parse(String.trim(raw)) do
      {n, ""} when n != 0 -> {:ok, n}
      _ -> {:error, :invalid_delta}
    end
  end

  defp parse_non_zero_int(_), do: {:error, :invalid_delta}

  defp authorize_superadmin?(scope), do: FeatureFlags.authorize_superadmin(scope) == :ok

  defp format_resync_reason(%{message: msg}) when is_binary(msg) and msg != "", do: msg
  defp format_resync_reason({tag, detail}) when is_atom(tag), do: "#{tag} (#{inspect(detail)})"
  defp format_resync_reason(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp format_resync_reason(reason), do: inspect(reason)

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
