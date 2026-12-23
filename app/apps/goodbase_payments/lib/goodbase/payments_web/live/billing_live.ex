defmodule GoodBase.PaymentsWeb.BillingLive do
  @moduledoc """
  Account billing LiveView mounted at `/dashboard/accounts/:account_slug/billing`.

  Displays the account's current subscription status, assigned plan, seats,
  localized plan picker for first-time checkout, Stripe Customer Portal
  `flow_data` deep-link actions, and mirrored invoice history.
  """
  use GoodBase.PaymentsWeb, :live_view

  alias GoodBase.Accounts.Scope
  alias GoodBase.Authorization
  alias GoodBase.Payments.{Checkout, Orders, Portal, Queries}

  on_mount {GoodBaseWeb.UserAuth, {:require_permission, "billing:view"}}

  @impl true
  def mount(_params, _session, socket) do
    {:ok, load_billing(socket)}
  end

  @doc "Reloads billing permissions and summary when account roles change."
  @spec permissions_changed(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def permissions_changed(socket), do: load_billing(socket)

  @impl true
  def handle_event("select_currency", %{"currency" => currency}, socket) do
    if currency in socket.assigns.summary.currencies do
      plans = Queries.catalog_for_currency(currency, socket.assigns.interval)
      products = Queries.products_for_currency(currency)

      {:noreply,
       assign(socket,
         selected_currency: currency,
         plans: plans,
         credit_packs: Enum.filter(products, & &1.credit_pack?),
         one_time_products: Enum.reject(products, & &1.credit_pack?)
       )}
    else
      {:noreply, socket}
    end
  end

  def handle_event("select_interval", %{"interval" => raw}, socket) do
    interval = if raw == "annual", do: :annual, else: :monthly
    plans = Queries.catalog_for_currency(socket.assigns.selected_currency, interval)
    {:noreply, assign(socket, interval: interval, plans: plans)}
  end

  def handle_event("start_checkout", %{"plan" => plan_key}, socket) do
    scope = socket.assigns.current_scope
    currency = socket.assigns.selected_currency
    interval = socket.assigns.interval

    case Checkout.create_session(scope, plan_key,
           interval: interval,
           currency: currency,
           seat_quantity: max(socket.assigns.summary.seat_count, 1)
         ) do
      {:ok, %{url: url}} ->
        {:noreply, redirect(socket, external: url)}

      {:error, :active_subscription_exists} ->
        {:noreply,
         socket
         |> put_flash(
           :info,
           "This account already has an active subscription. Use the billing portal to switch plans."
         )
         |> load_billing()}

      {:error, :unauthorized} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "You do not have permission to start checkout for this account."
         )}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, "Unable to start checkout: #{format_error(reason)}")}
    end
  end

  def handle_event("buy_product", %{"product" => product_key}, socket) do
    scope = socket.assigns.current_scope
    currency = socket.assigns.selected_currency

    case Orders.create_checkout_session(scope, product_key, currency: currency) do
      {:ok, %{url: url}} ->
        {:noreply, redirect(socket, external: url)}

      {:error, :unauthorized} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "You do not have permission to purchase products for this account."
         )}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, "Unable to start purchase: #{format_error(reason)}")}
    end
  end

  def handle_event("open_portal", %{"flow" => raw_flow}, socket) do
    scope = socket.assigns.current_scope

    case parse_portal_flow(raw_flow) do
      {:ok, flow} ->
        case Portal.create_session(scope, flow) do
          {:ok, %{url: url}} ->
            {:noreply, redirect(socket, external: url)}

          {:error, :unauthorized} ->
            {:noreply,
             put_flash(
               socket,
               :error,
               "You do not have permission to manage billing for this account."
             )}

          {:error, reason} ->
            {:noreply,
             put_flash(
               socket,
               :error,
               "Unable to open the billing portal: #{format_error(reason)}"
             )}
        end

      :error ->
        {:noreply, put_flash(socket, :error, "Unsupported billing portal action.")}
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div id="billing-page" class="space-y-6">
      <.header>
        Billing
        <:subtitle>
          Subscription plan, payment methods, and invoice history for {@current_account.name}.
        </:subtitle>
        <:actions :if={@can_manage? and not is_nil(@summary.live_subscription)}>
          <.button
            id="billing-portal-home-btn"
            variant="primary"
            size="sm"
            phx-click="open_portal"
            phx-value-flow="home"
            phx-disable-with="Redirecting…"
          >
            Manage billing
          </.button>
        </:actions>
      </.header>

      <.notice :if={@impersonating?} id="billing-impersonation-notice" kind="info">
        Billing actions are disabled while impersonating another user.
      </.notice>

      <.notice :if={@summary.status == :past_due} id="billing-past-due-notice" kind="error">
        <:title>Payment failed</:title>
        Your latest invoice could not be paid. Update your payment method or pay the open invoice to keep your plan active.
        <:actions>
          <.button
            :if={@summary.open_invoice}
            id="billing-pay-invoice-link"
            href={@summary.open_invoice.hosted_invoice_url}
            variant="primary"
            size="sm"
          >
            Pay open invoice
          </.button>
          <.button
            :if={@can_manage?}
            id="billing-past-due-update-card-btn"
            variant="outline"
            size="sm"
            phx-click="open_portal"
            phx-value-flow="payment_method_update"
            phx-disable-with="Redirecting…"
          >
            Update payment method
          </.button>
        </:actions>
      </.notice>

      <.notice :if={@summary.status in [:unpaid, :paused]} id="billing-paused-notice" kind="warning">
        <:title>Plan stopped</:title>
        Your paid subscription is currently {status_label(@summary.status) |> String.downcase()} and the account is on the free tier.
      </.notice>

      <.panel id="billing-summary" title="Current subscription" icon="hero-credit-card">
        <.list>
          <:item title="Plan">
            {plan_label(@summary)}
          </:item>
          <:item title="Status">
            <.status_badge id="billing-status-badge" kind={status_kind(@summary.status)} dot>
              {status_label(@summary.status)}
            </.status_badge>
          </:item>
          <:item title="Active seats">
            {@summary.seat_count}
          </:item>
          <:item
            :if={@summary.subscription && @summary.subscription.current_period_end}
            title="Current period ends"
          >
            {format_date(@summary.subscription.current_period_end)}
          </:item>
          <:item :if={@summary.subscription && @summary.subscription.currency} title="Currency">
            {String.upcase(@summary.subscription.currency)}
          </:item>
        </.list>

        <div
          :if={@can_manage? and not is_nil(@summary.live_subscription)}
          id="billing-portal-actions"
          class="mt-4 flex flex-wrap gap-2 border-t border-base-300 pt-4"
        >
          <.button
            :if={@can_switch_plan?}
            id="billing-portal-switch-plan-btn"
            variant="soft"
            size="sm"
            phx-click="open_portal"
            phx-value-flow="subscription_update"
            phx-disable-with="Redirecting…"
          >
            Switch plan
          </.button>
          <.button
            id="billing-portal-payment-method-btn"
            variant="soft"
            size="sm"
            phx-click="open_portal"
            phx-value-flow="payment_method_update"
            phx-disable-with="Redirecting…"
          >
            Update payment method
          </.button>
          <.button
            id="billing-portal-customer-details-btn"
            variant="soft"
            size="sm"
            phx-click="open_portal"
            phx-value-flow="customer_update"
            phx-disable-with="Redirecting…"
          >
            Billing details &amp; tax ID
          </.button>
          <.button
            id="billing-portal-cancel-btn"
            variant="outline"
            size="sm"
            phx-click="open_portal"
            phx-value-flow="subscription_cancel"
            phx-disable-with="Redirecting…"
          >
            Cancel subscription
          </.button>
        </div>
      </.panel>

      <.panel
        :if={is_nil(@summary.live_subscription) and @plans != []}
        id="billing-plans"
        title="Choose a plan"
        icon="hero-squares-2x2"
      >
        <:actions>
          <div class="flex flex-wrap items-center gap-2">
            <div
              :if={@has_annual?}
              id="billing-interval-toggle"
              role="group"
              aria-label="Billing interval"
              class="flex items-center gap-1"
            >
              <.button
                id="billing-interval-monthly-btn"
                variant={if(@interval == :monthly, do: "primary", else: "outline")}
                size="sm"
                phx-click="select_interval"
                phx-value-interval="monthly"
                aria-pressed={to_string(@interval == :monthly)}
              >
                Monthly
              </.button>
              <.button
                id="billing-interval-annual-btn"
                variant={if(@interval == :annual, do: "primary", else: "outline")}
                size="sm"
                phx-click="select_interval"
                phx-value-interval="annual"
                aria-pressed={to_string(@interval == :annual)}
              >
                Annual
              </.button>
            </div>

            <div
              :if={length(@summary.currencies) > 1}
              id="billing-currency-select"
              role="group"
              aria-label="Currency"
              class="flex items-center gap-1"
            >
              <.button
                :for={code <- @summary.currencies}
                id={"billing-currency-#{code}-btn"}
                variant={if(@selected_currency == code, do: "primary", else: "outline")}
                size="sm"
                phx-click="select_currency"
                phx-value-currency={code}
                aria-pressed={to_string(@selected_currency == code)}
              >
                {String.upcase(code)}
              </.button>
            </div>
          </div>
        </:actions>

        <div class="grid gap-4 md:grid-cols-3">
          <div
            :for={plan <- @plans}
            id={"billing-plan-#{plan.key}"}
            class="flex flex-col justify-between gap-4 rounded-sm border border-base-300 p-4"
          >
            <div class="space-y-2">
              <div class="flex items-center justify-between gap-2">
                <h3 class="text-sm font-semibold">{plan.name}</h3>
                <.status_badge :if={plan.trial_days} kind="neutral">
                  {plan.trial_days}-day trial
                </.status_badge>
              </div>

              <p class="font-mono text-lg font-semibold" id={"billing-plan-price-#{plan.key}"}>
                <%= cond do %>
                  <% plan.free? -> %>
                    Free
                  <% is_binary(plan.contact) -> %>
                    Custom
                  <% is_binary(plan.base_price) -> %>
                    {plan.base_price}<span class="text-xs font-normal text-muted">/{interval_unit(
                      @interval
                    )}</span>
                  <% true -> %>
                    Unavailable
                <% end %>
              </p>

              <p :if={is_binary(plan.seat_price)} class="font-mono text-xs text-muted">
                + {plan.seat_price} / seat / {interval_unit(@interval)}
              </p>
            </div>

            <div>
              <%= cond do %>
                <% plan.free? -> %>
                  <.status_badge kind="neutral">Default tier</.status_badge>
                <% is_binary(plan.contact) -> %>
                  <.button
                    id={"billing-contact-#{plan.key}"}
                    href={"mailto:#{plan.contact}"}
                    variant="outline"
                    size="sm"
                  >
                    Contact sales
                  </.button>
                <% @can_manage? and plan.checkout_ready? -> %>
                  <.button
                    id={"billing-choose-#{plan.key}"}
                    variant="primary"
                    size="sm"
                    phx-click="start_checkout"
                    phx-value-plan={plan.key}
                    phx-disable-with="Redirecting…"
                  >
                    Choose {plan.name}
                  </.button>
                <% not @can_manage? -> %>
                  <span class="text-xs text-muted">Owner permission required</span>
                <% true -> %>
                  <span class="text-xs text-muted">Checkout unavailable</span>
              <% end %>
            </div>
          </div>
        </div>
      </.panel>

      <.panel
        :if={@show_credits?}
        id="billing-credits"
        title="Prepaid credits"
        icon="hero-bolt"
      >
        <:actions :if={length(@summary.currencies) > 1 and @credit_packs != []}>
          <div
            id="billing-credits-currency-select"
            role="group"
            aria-label="Currency"
            class="flex items-center gap-1"
          >
            <.button
              :for={code <- @summary.currencies}
              id={"billing-credits-currency-#{code}-btn"}
              variant={if(@selected_currency == code, do: "primary", else: "outline")}
              size="sm"
              phx-click="select_currency"
              phx-value-currency={code}
              aria-pressed={to_string(@selected_currency == code)}
            >
              {String.upcase(code)}
            </.button>
          </div>
        </:actions>

        <div :if={@summary.credits.low_balance?} class="mb-4">
          <.notice id="billing-low-credits-notice" kind="warning">
            <:title>Low credit balance</:title>
            Your balance ({@summary.credits.balance} credits) is below the {@summary.credits.low_balance_threshold}-credit threshold.
          </.notice>
        </div>

        <.list>
          <:item title="Available credits">
            <span id="billing-credit-balance" class="font-mono font-semibold">
              {@summary.credits.balance}
            </span>
          </:item>
          <:item title="Lifetime granted">
            <span class="font-mono">{@summary.credits.lifetime_granted}</span>
          </:item>
          <:item title="Lifetime consumed">
            <span class="font-mono">{@summary.credits.lifetime_consumed}</span>
          </:item>
        </.list>

        <div
          :if={@credit_packs != []}
          id="billing-credit-packs"
          class="mt-4 grid gap-4 border-t border-base-300 pt-4 md:grid-cols-3"
        >
          <div
            :for={pack <- @credit_packs}
            id={"billing-product-#{pack.key}"}
            class="flex flex-col justify-between gap-3 rounded-sm border border-base-300 p-4"
          >
            <div class="space-y-1.5">
              <div class="flex items-center justify-between gap-2">
                <h3 class="text-sm font-semibold">{pack.name}</h3>
                <.status_badge :if={pack.bonus_credits > 0} kind="primary">
                  +{pack.bonus_credits} bonus
                </.status_badge>
              </div>
              <p class="font-mono text-lg font-semibold" id={"billing-product-price-#{pack.key}"}>
                {pack.price || "Unavailable"}
              </p>
              <p class="font-mono text-xs text-muted">
                {pack.total_credits} credits total
              </p>
            </div>

            <div>
              <%= cond do %>
                <% @can_manage? and pack.checkout_ready? -> %>
                  <.button
                    id={"billing-buy-#{pack.key}"}
                    variant="primary"
                    size="sm"
                    phx-click="buy_product"
                    phx-value-product={pack.key}
                    phx-disable-with="Redirecting…"
                  >
                    Buy {pack.name}
                  </.button>
                <% not @can_manage? -> %>
                  <span class="text-xs text-muted">Owner permission required</span>
                <% true -> %>
                  <span class="text-xs text-muted">Checkout unavailable</span>
              <% end %>
            </div>
          </div>
        </div>

        <div :if={@summary.credits.transactions != []} class="mt-4 border-t border-base-300 pt-4">
          <.table
            id="billing-credit-transactions-table"
            rows={@summary.credits.transactions}
            empty={@summary.credits.transactions == []}
          >
            <:col :let={tx} label="Date">
              {format_date(tx.inserted_at)}
            </:col>
            <:col :let={tx} label="Type">
              <.status_badge kind={credit_kind_badge(tx.kind)}>
                {tx.kind |> Atom.to_string() |> String.capitalize()}
              </.status_badge>
            </:col>
            <:col :let={tx} label="Description">
              {tx.description || "—"}
            </:col>
            <:col :let={tx} label="Credits">
              <span class="font-mono">{format_signed_credits(tx.amount)}</span>
            </:col>
            <:col :let={tx} label="Balance">
              <span class="font-mono">{tx.balance_after}</span>
            </:col>
          </.table>
        </div>
      </.panel>

      <.panel
        :if={@show_orders?}
        id="billing-orders"
        title="One-time purchases"
        icon="hero-shopping-bag"
      >
        <div
          :if={@one_time_products != []}
          id="billing-one-time-products"
          class="mb-4 grid gap-4 md:grid-cols-3"
        >
          <div
            :for={product <- @one_time_products}
            id={"billing-product-#{product.key}"}
            class="flex flex-col justify-between gap-3 rounded-sm border border-base-300 p-4"
          >
            <div class="space-y-1.5">
              <h3 class="text-sm font-semibold">{product.name}</h3>
              <p
                class="font-mono text-lg font-semibold"
                id={"billing-product-price-#{product.key}"}
              >
                {product.price || "Unavailable"}
              </p>
            </div>

            <div>
              <%= cond do %>
                <% @can_manage? and product.checkout_ready? -> %>
                  <.button
                    id={"billing-buy-#{product.key}"}
                    variant="primary"
                    size="sm"
                    phx-click="buy_product"
                    phx-value-product={product.key}
                    phx-disable-with="Redirecting…"
                  >
                    Buy {product.name}
                  </.button>
                <% not @can_manage? -> %>
                  <span class="text-xs text-muted">Owner permission required</span>
                <% true -> %>
                  <span class="text-xs text-muted">Checkout unavailable</span>
              <% end %>
            </div>
          </div>
        </div>

        <.table
          id="billing-orders-table"
          rows={@summary.orders}
          empty={@summary.orders == []}
        >
          <:col :let={order} label="Date">
            {format_date(order.paid_at || order.inserted_at)}
          </:col>
          <:col :let={order} label="Product">
            {order.product_key}
          </:col>
          <:col :let={order} label="Status">
            <.status_badge kind={order_status_kind(order.status)}>
              {order_status_label(order.status)}
            </.status_badge>
          </:col>
          <:col :let={order} label="Amount">
            <span class="font-mono">{Queries.format_order_amount(order)}</span>
          </:col>
          <:action :let={order}>
            <.text_link
              :if={order.receipt_url}
              href={order.receipt_url}
              aria-label={"View receipt for #{order.product_key} on #{format_date(order.paid_at || order.inserted_at)} (#{Queries.format_order_amount(order)})"}
            >
              Receipt
            </.text_link>
          </:action>
          <:empty_state>
            <.empty_state icon="hero-shopping-bag" title="No one-time orders yet">
              Completed credit pack and add-on orders appear here.
            </.empty_state>
          </:empty_state>
        </.table>
      </.panel>

      <.panel id="billing-invoices" title="Invoices" icon="hero-document-text">
        <.table
          id="billing-invoices-table"
          rows={@summary.invoices}
          empty={@summary.invoices == []}
        >
          <:col :let={inv} label="Date">
            {format_date(inv.period_end || inv.inserted_at)}
          </:col>
          <:col :let={inv} label="Status">
            <.status_badge kind={invoice_status_kind(inv.status)}>
              {String.capitalize(inv.status)}
            </.status_badge>
          </:col>
          <:col :let={inv} label="Amount">
            <span class="font-mono">{Queries.format_invoice_amount(inv)}</span>
          </:col>
          <:action :let={inv}>
            <div class="inline-flex items-center gap-3">
              <.text_link
                :if={inv.hosted_invoice_url}
                href={inv.hosted_invoice_url}
                aria-label={"View invoice for #{format_date(inv.period_end || inv.inserted_at)} (#{Queries.format_invoice_amount(inv)})"}
              >
                View
              </.text_link>
              <.text_link
                :if={inv.invoice_pdf}
                href={inv.invoice_pdf}
                aria-label={"Download PDF invoice for #{format_date(inv.period_end || inv.inserted_at)} (#{Queries.format_invoice_amount(inv)})"}
              >
                PDF
              </.text_link>
            </div>
          </:action>
          <:empty_state>
            <.empty_state icon="hero-document-text" title="No invoices yet">
              Invoices appear here once your account starts a paid subscription.
            </.empty_state>
          </:empty_state>
        </.table>
      </.panel>
    </div>
    """
  end

  defp load_billing(socket) do
    scope = socket.assigns.current_scope
    account = socket.assigns.current_account
    summary = Queries.account_billing_summary(account.id)
    impersonating? = Scope.impersonating?(scope)
    can_manage? = Authorization.can?(scope, "billing:manage") and not impersonating?
    selected_currency = resolve_selected_currency(socket.assigns[:selected_currency], summary)
    interval = socket.assigns[:interval] || :monthly
    plans = Queries.catalog_for_currency(selected_currency, interval)
    products = Queries.products_for_currency(selected_currency)
    credit_packs = Enum.filter(products, & &1.credit_pack?)
    one_time_products = Enum.reject(products, & &1.credit_pack?)

    assign(socket,
      page_title: "Billing",
      active_nav: :billing,
      breadcrumbs: [
        %{label: account.name, href: ~p"/dashboard/accounts/#{account.slug}"},
        %{label: "Billing"}
      ],
      summary: summary,
      impersonating?: impersonating?,
      can_manage?: can_manage?,
      can_switch_plan?: Portal.can_update_subscription?(summary.live_subscription),
      selected_currency: selected_currency,
      interval: interval,
      has_annual?: Enum.any?(plans, & &1.has_annual?),
      plans: plans,
      credit_packs: credit_packs,
      one_time_products: one_time_products,
      show_credits?: show_credits?(credit_packs, summary.credits),
      show_orders?: one_time_products != [] or summary.orders != []
    )
  end

  defp resolve_selected_currency(current, summary) do
    candidate =
      current || (summary.customer && summary.customer.currency) || summary.default_currency

    if candidate in summary.currencies, do: candidate, else: summary.default_currency
  end

  defp show_credits?(credit_packs, credits) do
    credit_packs != [] or credits.balance != 0 or credits.transactions != []
  end

  defp parse_portal_flow("home"), do: {:ok, :home}
  defp parse_portal_flow("payment_method_update"), do: {:ok, :payment_method_update}
  defp parse_portal_flow("customer_update"), do: {:ok, :customer_update}
  defp parse_portal_flow("subscription_update"), do: {:ok, :subscription_update}
  defp parse_portal_flow("subscription_cancel"), do: {:ok, :subscription_cancel}
  defp parse_portal_flow("subscription_pause"), do: {:ok, :subscription_pause}
  defp parse_portal_flow(_), do: :error

  defp plan_label(%{active_plan: %{name: name}}), do: name

  defp plan_label(%{subscription: %{plan_key: key}}) when is_binary(key),
    do: String.capitalize(key)

  defp plan_label(_), do: "Free"

  defp status_kind(status) when status in [:active, :trialing], do: "primary"
  defp status_kind(status) when status in [:past_due, :unpaid], do: "error"
  defp status_kind(_), do: "neutral"

  defp status_label(:none), do: "Free"
  defp status_label(:past_due), do: "Past due"
  defp status_label(status), do: status |> Atom.to_string() |> String.capitalize()

  defp invoice_status_kind("paid"), do: "primary"
  defp invoice_status_kind("open"), do: "error"
  defp invoice_status_kind("uncollectible"), do: "error"
  defp invoice_status_kind(_), do: "neutral"

  defp order_status_kind(:paid), do: "primary"
  defp order_status_kind(status) when status in [:disputed, :failed], do: "error"
  defp order_status_kind(status) when status in [:refunded, :partially_refunded], do: "warning"
  defp order_status_kind(_), do: "neutral"

  defp order_status_label(:partially_refunded), do: "Partially refunded"
  defp order_status_label(status), do: status |> Atom.to_string() |> String.capitalize()

  defp credit_kind_badge(kind) when kind in [:purchase, :bonus, :grant], do: "primary"
  defp credit_kind_badge(kind) when kind in [:refund, :expire], do: "error"
  defp credit_kind_badge(_), do: "neutral"

  defp format_signed_credits(amount) when amount > 0, do: "+#{amount}"
  defp format_signed_credits(amount), do: Integer.to_string(amount)

  defp interval_unit(:annual), do: "yr"
  defp interval_unit(:monthly), do: "mo"

  defp format_date(nil), do: "—"
  defp format_date(%DateTime{} = dt), do: Calendar.strftime(dt, "%Y-%m-%d")

  defp format_error({:missing_prices, keys}),
    do: "prices not configured in Stripe (#{Enum.join(keys, ", ")})"

  defp format_error(reason) when is_atom(reason),
    do: reason |> Atom.to_string() |> String.replace("_", " ")

  defp format_error(%{message: msg}) when is_binary(msg), do: msg
  defp format_error(_reason), do: "please try again"
end
