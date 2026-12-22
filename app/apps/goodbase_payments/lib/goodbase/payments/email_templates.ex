defmodule GoodBase.Payments.EmailTemplates do
  @moduledoc """
  Liquid email templates for `apps/goodbase_payments`.

  Stripe sends receipts and invoice PDFs directly; these templates cover the
  three GoodBase billing lifecycle emails (`payment_failed`, `trial_ending`,
  and `subscription_ended`).
  """
  @behaviour GoodBase.EmailTemplates.Source

  alias GoodBase.EmailTemplates.Template

  @dir Path.expand("../../../priv/email_templates/payments", __DIR__)
  @names ~w(payment_failed trial_ending subscription_ended low_credits)

  for name <- @names, ext <- ~w(subject text html) do
    @external_resource Path.join(@dir, "#{name}.#{ext}.liquid")
  end

  @defaults Map.new(@names, &{&1, Template.read_defaults(@dir, &1)})

  @impl true
  @doc "Returns `\"payments\"`."
  @spec key() :: String.t()
  def key, do: "payments"

  @impl true
  @doc "Returns the group heading."
  @spec name() :: String.t()
  def name, do: "Billing"

  @impl true
  @doc "Returns the billing email templates."
  @spec templates() :: [Template.t()]
  def templates do
    [
      %Template{
        key: "payments:payment_failed",
        label: "Invoice payment failed",
        description: "Sent to billing viewers when a subscription invoice payment fails.",
        defaults: @defaults["payment_failed"],
        sample: %{
          "account_name" => "Acme Corp",
          "amount_formatted" => "$49.00",
          "invoice_url" => "https://invoice.stripe.com/i/acct_123/invst_example",
          "billing_url" => "https://example.com/dashboard/accounts/acme/billing"
        }
      },
      %Template{
        key: "payments:trial_ending",
        label: "Subscription trial ending",
        description: "Sent to billing viewers before an active trial converts to billing.",
        defaults: @defaults["trial_ending"],
        sample: %{
          "account_name" => "Acme Corp",
          "plan_name" => "Team",
          "trial_end_date" => "2026-12-31",
          "billing_url" => "https://example.com/dashboard/accounts/acme/billing"
        }
      },
      %Template{
        key: "payments:subscription_ended",
        label: "Subscription ended",
        description: "Sent to billing viewers when a paid subscription ends.",
        defaults: @defaults["subscription_ended"],
        sample: %{
          "account_name" => "Acme Corp",
          "plan_name" => "Team",
          "billing_url" => "https://example.com/dashboard/accounts/acme/billing"
        }
      },
      %Template{
        key: "payments:low_credits",
        label: "Low credit balance",
        description:
          "Sent to billing viewers when an account's prepaid credit balance falls below its threshold.",
        defaults: @defaults["low_credits"],
        sample: %{
          "account_name" => "Acme Corp",
          "balance" => 45,
          "threshold" => 100,
          "billing_url" => "https://example.com/dashboard/accounts/acme/billing"
        }
      }
    ]
  end
end
