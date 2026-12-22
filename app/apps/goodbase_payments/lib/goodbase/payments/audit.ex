defmodule GoodBase.Payments.Audit do
  @moduledoc """
  Thin audit wrappers over `GoodBase.Audit.log/4` for member-initiated and
  Stripe-initiated billing actions.
  """

  alias GoodBase.Accounts.Scope
  alias GoodBase.Audit, as: CoreAudit

  @type actor :: Scope.t() | {:system, String.t(), String.t()}

  @doc "Logs that a member initiated a Stripe Checkout session."
  @spec checkout_started(Scope.t(), String.t(), map()) :: :ok
  def checkout_started(%Scope{} = scope, session_id, metadata \\ %{}) do
    log(scope, "payments.checkout.started", {"checkout_session", session_id}, metadata)
  end

  @doc "Logs that a member opened a Stripe Customer Portal session."
  @spec portal_opened(Scope.t(), String.t(), map()) :: :ok
  def portal_opened(%Scope{} = scope, session_id, metadata \\ %{}) do
    log(scope, "payments.portal.opened", {"portal_session", session_id}, metadata)
  end

  @doc "Logs creation of a mirrored billing customer."
  @spec customer_created(actor(), String.t(), map()) :: :ok
  def customer_created(actor, customer_id, metadata \\ %{}) do
    log(actor, "payments.customer.created", {"payments_customer", customer_id}, metadata)
  end

  @doc "Logs a synchronized subscription state change."
  @spec subscription_synced(actor(), String.t(), map()) :: :ok
  def subscription_synced(actor, subscription_id, metadata \\ %{}) do
    log(
      actor,
      "payments.subscription.synced",
      {"payments_subscription", subscription_id},
      metadata
    )
  end

  @doc "Logs that a subscription ended."
  @spec subscription_ended(actor(), String.t(), map()) :: :ok
  def subscription_ended(actor, subscription_id, metadata \\ %{}) do
    log(
      actor,
      "payments.subscription.ended",
      {"payments_subscription", subscription_id},
      metadata
    )
  end

  @doc "Logs a failed invoice payment."
  @spec invoice_payment_failed(actor(), String.t(), map()) :: :ok
  def invoice_payment_failed(actor, invoice_id, metadata \\ %{}) do
    log(actor, "payments.invoice.payment_failed", {"payments_invoice", invoice_id}, metadata)
  end

  @doc "Logs an automatic seat quantity sync to Stripe."
  @spec seats_synced(actor(), String.t(), map()) :: :ok
  def seats_synced(actor, subscription_id, metadata \\ %{}) do
    log(actor, "payments.seats.synced", {"payments_subscription", subscription_id}, metadata)
  end

  @doc "Logs an open-invoice retry attempt triggered after payment method updates."
  @spec invoice_retried(actor(), String.t(), map()) :: :ok
  def invoice_retried(actor, invoice_id, metadata \\ %{}) do
    log(actor, "payments.invoice.retried", {"payments_invoice", invoice_id}, metadata)
  end

  @doc "Logs metered usage units reported to Stripe Billing Meters."
  @spec usage_reported(actor(), String.t(), map()) :: :ok
  def usage_reported(actor, report_id, metadata \\ %{}) do
    log(actor, "payments.usage.reported", {"payments_usage_report", report_id}, metadata)
  end

  @doc "Logs that a member initiated a one-time product or credit pack Checkout session."
  @spec order_checkout_started(Scope.t(), String.t(), map()) :: :ok
  def order_checkout_started(%Scope{} = scope, session_id, metadata \\ %{}) do
    log(scope, "payments.order.checkout_started", {"checkout_session", session_id}, metadata)
  end

  @doc "Logs a mirrored one-time order status synchronization."
  @spec order_synced(actor(), String.t(), map()) :: :ok
  def order_synced(actor, order_id, metadata \\ %{}) do
    log(actor, "payments.order.synced", {"payments_order", order_id}, metadata)
  end

  @doc "Logs a full or partial refund applied to a mirrored one-time order."
  @spec order_refunded(actor(), String.t(), map()) :: :ok
  def order_refunded(actor, order_id, metadata \\ %{}) do
    log(actor, "payments.order.refunded", {"payments_order", order_id}, metadata)
  end

  @doc "Logs a dispute opened or closed against a mirrored one-time order."
  @spec order_disputed(actor(), String.t(), map()) :: :ok
  def order_disputed(actor, order_id, metadata \\ %{}) do
    log(actor, "payments.order.disputed", {"payments_order", order_id}, metadata)
  end

  @doc "Logs prepaid credits granted to an account."
  @spec credits_granted(actor(), String.t(), map()) :: :ok
  def credits_granted(actor, transaction_id, metadata \\ %{}) do
    log(
      actor,
      "payments.credits.granted",
      {"payments_credit_transaction", transaction_id},
      metadata
    )
  end

  @doc "Logs a manual, refund, or expiry credit ledger adjustment."
  @spec credits_adjusted(actor(), String.t(), map()) :: :ok
  def credits_adjusted(actor, transaction_id, metadata \\ %{}) do
    log(
      actor,
      "payments.credits.adjusted",
      {"payments_credit_transaction", transaction_id},
      metadata
    )
  end

  @doc "Builds a Stripe system actor tuple for `account_id`."
  @spec stripe_actor(String.t()) :: {:system, String.t(), String.t()}
  def stripe_actor(account_id) when is_binary(account_id), do: {:system, "stripe", account_id}

  defp log(actor, action, resource, metadata) do
    CoreAudit.log(actor, action, resource, metadata: stringify_keys(metadata))
  end

  defp stringify_keys(map) when is_map(map) do
    Map.new(map, fn
      {k, v} when is_atom(k) -> {Atom.to_string(k), stringify_value(v)}
      {k, v} -> {to_string(k), stringify_value(v)}
    end)
  end

  defp stringify_value(v) when is_atom(v) and v not in [nil, true, false], do: Atom.to_string(v)
  defp stringify_value(v) when is_map(v), do: stringify_keys(v)
  defp stringify_value(v), do: v
end
