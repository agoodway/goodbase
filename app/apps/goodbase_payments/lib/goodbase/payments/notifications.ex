defmodule GoodBase.Payments.Notifications do
  @moduledoc """
  Account notification kinds for `apps/goodbase_payments`.

  Stripe sends receipts and paid-invoice emails directly; GoodBase sends
  actionable billing lifecycle notices (`payments:payment_failed`,
  `payments:trial_ending`, and `payments:subscription_ended`) to members holding
  `billing:view`.
  """
  @behaviour GoodBase.Notifications.Source

  alias GoodBase.{Accounts, Authorization}
  alias GoodBase.Notifications, as: CoreNotifications
  alias GoodBase.Notifications.Kind

  @impl true
  @doc "Returns `\"payments\"`."
  @spec key() :: String.t()
  def key, do: "payments"

  @impl true
  @doc "Returns the group heading."
  @spec name() :: String.t()
  def name, do: "Billing"

  @impl true
  @doc "Returns the billing notification kinds."
  @spec kinds() :: [Kind.t()]
  def kinds do
    [
      %Kind{
        name: "payments:payment_failed",
        label: "Invoice payment failed",
        description: "A subscription invoice payment failed and requires attention.",
        permission: "billing:view",
        defaults: %{in_app: :immediate, email: :immediate}
      },
      %Kind{
        name: "payments:trial_ending",
        label: "Subscription trial ending soon",
        description: "The account's subscription trial is ending soon.",
        permission: "billing:view",
        defaults: %{in_app: :immediate, email: :immediate}
      },
      %Kind{
        name: "payments:subscription_ended",
        label: "Subscription ended",
        description: "The account's paid subscription ended and reverted to the free plan.",
        permission: "billing:view",
        defaults: %{in_app: :immediate, email: :immediate}
      },
      %Kind{
        name: "payments:low_credits",
        label: "Low credit balance",
        description: "The account's prepaid credit balance dropped below its warning threshold.",
        permission: "billing:view",
        defaults: %{in_app: :immediate, email: :immediate}
      }
    ]
  end

  @doc """
  Sends a billing notification of `kind_name` to every unlocked member of
  `account_id` who holds `billing:view`.
  """
  @spec notify_account(String.t(), String.t(), map(), keyword()) :: :ok
  def notify_account(account_id, kind_name, params, opts \\ [])
      when is_binary(account_id) and is_binary(kind_name) and is_map(params) do
    member_ids =
      account_id
      |> Accounts.list_account_members()
      |> Enum.map(& &1.user_id)

    recipients =
      account_id
      |> Authorization.member_user_ids(member_ids, "billing:view")
      |> MapSet.to_list()

    if recipients != [] do
      _ =
        CoreNotifications.notify(
          account_id,
          kind_name,
          recipients,
          Keyword.merge([params: params], opts)
        )
    end

    :ok
  end

  @impl true
  @doc "Renders a billing notification for its reader, re-checking `billing:view`."
  def render(%{kind: "payments:payment_failed", params: params}, scope) do
    amount = params["amount_formatted"]

    body =
      if is_binary(amount) and amount != "" do
        "Payment of #{amount} failed. Update your payment method or pay the open invoice."
      else
        "Your recent invoice payment failed. Update your payment method or pay the open invoice."
      end

    %{
      title: "Invoice payment failed",
      body: body,
      path: billing_path(scope)
    }
  end

  def render(%{kind: "payments:trial_ending", params: params}, scope) do
    plan = params["plan_name"] || "your subscription"
    trial_end = params["trial_end_date"]

    body =
      if is_binary(trial_end) and trial_end != "" do
        "Your trial for #{plan} ends on #{trial_end}."
      else
        "Your trial for #{plan} ends soon."
      end

    %{
      title: "Subscription trial ending soon",
      body: body,
      path: billing_path(scope)
    }
  end

  def render(%{kind: "payments:subscription_ended", params: params}, scope) do
    plan = params["plan_name"] || "your paid plan"

    %{
      title: "Subscription ended",
      body: "Your #{plan} subscription ended. Visit billing to choose a new plan.",
      path: billing_path(scope)
    }
  end

  def render(%{kind: "payments:low_credits", params: params}, scope) do
    balance = params["balance"]
    threshold = params["threshold"]

    body =
      if not is_nil(balance) and not is_nil(threshold) do
        "Your credit balance dropped to #{balance} credits (below the #{threshold} credit threshold). Visit billing to top up."
      else
        "Your prepaid credit balance is running low. Visit billing to top up."
      end

    %{
      title: "Low credit balance",
      body: body,
      path: billing_path(scope)
    }
  end

  def render(_notification, _scope) do
    %{title: "Billing update", body: nil, path: nil}
  end

  defp billing_path(scope) do
    if scope.account != nil and Authorization.can?(scope, "billing:view") do
      "/dashboard/accounts/#{scope.account.slug}/billing"
    end
  end
end
