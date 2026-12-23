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

  @account %{"name" => "Acme Corp"}
  @billing_url "https://example.com/dashboard/accounts/acme/billing"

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
          "account" => @account,
          "kind" => %{"name" => "payments:payment_failed", "label" => "Invoice payment failed"},
          "notification" => %{
            "subject" => "Payment failed for Acme Corp",
            "text" =>
              "Payment of $49.00 failed. Update your payment method or pay the open invoice.",
            "title" => "Invoice payment failed",
            "body" =>
              "Payment of $49.00 failed. Update your payment method or pay the open invoice.",
            "url" => @billing_url
          }
        }
      },
      %Template{
        key: "payments:trial_ending",
        label: "Subscription trial ending",
        description: "Sent to billing viewers before an active trial converts to billing.",
        defaults: @defaults["trial_ending"],
        sample: %{
          "account" => @account,
          "kind" => %{
            "name" => "payments:trial_ending",
            "label" => "Subscription trial ending soon"
          },
          "notification" => %{
            "subject" => "Your trial for Acme Corp ends soon",
            "text" => "Your trial for Team ends on 2026-12-31.",
            "title" => "Subscription trial ending soon",
            "body" => "Your trial for Team ends on 2026-12-31.",
            "url" => @billing_url
          }
        }
      },
      %Template{
        key: "payments:subscription_ended",
        label: "Subscription ended",
        description: "Sent to billing viewers when a paid subscription ends.",
        defaults: @defaults["subscription_ended"],
        sample: %{
          "account" => @account,
          "kind" => %{"name" => "payments:subscription_ended", "label" => "Subscription ended"},
          "notification" => %{
            "subject" => "Subscription ended for Acme Corp",
            "text" => "Your Team subscription ended. Visit billing to choose a new plan.",
            "title" => "Subscription ended",
            "body" => "Your Team subscription ended. Visit billing to choose a new plan.",
            "url" => @billing_url
          }
        }
      },
      %Template{
        key: "payments:low_credits",
        label: "Low credit balance",
        description:
          "Sent to billing viewers when an account's prepaid credit balance falls below its threshold.",
        defaults: @defaults["low_credits"],
        sample: %{
          "account" => @account,
          "kind" => %{"name" => "payments:low_credits", "label" => "Low credit balance"},
          "notification" => %{
            "subject" => "Low credit balance for Acme Corp",
            "text" =>
              "Your credit balance dropped to 45 credits (below the 100 credit threshold). Visit billing to top up.",
            "title" => "Low credit balance",
            "body" =>
              "Your credit balance dropped to 45 credits (below the 100 credit threshold). Visit billing to top up.",
            "url" => @billing_url
          }
        }
      }
    ]
  end
end
