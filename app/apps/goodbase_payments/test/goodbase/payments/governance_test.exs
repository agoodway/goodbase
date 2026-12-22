defmodule GoodBase.Payments.GovernanceTest do
  use GoodBase.DataCase, async: false

  import GoodBase.AccountsFixtures

  alias GoodBase.{Accounts, Authorization, EmailTemplates}
  alias GoodBase.Accounts.Lifecycle, as: AccountLifecycle
  alias GoodBase.Accounts.Scope
  alias GoodBase.Hooks.Runtime

  alias GoodBase.Payments.{
    Customer,
    Lifecycle,
    Notifications,
    Permissions,
    Subscription,
    Telemetry
  }

  describe "permissions" do
    test "grants billing:view to Owner and Admin and billing:manage to Owner only" do
      owner = user_fixture()
      {:ok, account} = Accounts.create_account_with_owner(%{name: "Acme"}, owner)
      admin = user_fixture()
      member = user_fixture()
      account_user_fixture(admin, account, :admin)
      account_user_fixture(member, account, :member)

      {:ok, owner_scope} = Authorization.load_scope(Scope.for_user(owner), account)
      {:ok, admin_scope} = Authorization.load_scope(Scope.for_user(admin), account)
      {:ok, member_scope} = Authorization.load_scope(Scope.for_user(member), account)

      assert Permissions.key() == "billing"
      assert Authorization.can?(owner_scope, "billing:view")
      assert Authorization.can?(owner_scope, "billing:manage")
      assert Authorization.can?(admin_scope, "billing:view")
      refute Authorization.can?(admin_scope, "billing:manage")
      refute Authorization.can?(member_scope, "billing:view")
      refute Authorization.can?(member_scope, "billing:manage")
    end
  end

  describe "notifications and email templates" do
    test "renders billing notifications and hides path when reader lacks billing:view" do
      owner = user_fixture()
      {:ok, account} = Accounts.create_account_with_owner(%{name: "Acme"}, owner)
      member = user_fixture()
      account_user_fixture(member, account, :member)

      {:ok, owner_scope} = Authorization.load_scope(Scope.for_user(owner), account)
      {:ok, member_scope} = Authorization.load_scope(Scope.for_user(member), account)

      failed = %{kind: "payments:payment_failed", params: %{"amount_formatted" => "$49.00"}}
      rendered_owner = Notifications.render(failed, owner_scope)
      rendered_member = Notifications.render(failed, member_scope)

      assert rendered_owner.title == "Invoice payment failed"
      assert rendered_owner.body =~ "$49.00"
      assert rendered_owner.path == "/dashboard/accounts/#{account.slug}/billing"
      assert is_nil(rendered_member.path)

      trial = %{
        kind: "payments:trial_ending",
        params: %{"plan_name" => "Team", "trial_end_date" => "2026-12-31"}
      }

      assert Notifications.render(trial, owner_scope).body =~ "2026-12-31"

      ended = %{kind: "payments:subscription_ended", params: %{"plan_name" => "Team"}}
      assert Notifications.render(ended, owner_scope).body =~ "Team"
    end

    test "renders all billing email templates strictly against their sample maps" do
      for template <- GoodBase.Payments.EmailTemplates.templates() do
        parts = EmailTemplates.render(template.key, template.sample)
        assert is_binary(parts.subject) and parts.subject != ""
        assert is_binary(parts.text_body) and parts.text_body != ""
        assert is_binary(parts.html_body) and parts.html_body != ""
        assert parts.html_body =~ "Acme Corp"
      end
    end
  end

  describe "telemetry redaction" do
    test "redacts Stripe keys, webhook secrets, and tokenized URLs" do
      sanitized =
        Telemetry.sanitize_metadata(%{
          api: :v1,
          secret_key: "rk_live_secret",
          hosted_invoice_url: "https://invoice.stripe.com/i/secret",
          nested: %{token: "whsec_abc123", url: "https://checkout.stripe.com/c/pay/cs_test_123"}
        })

      assert sanitized.api == :v1
      assert sanitized.secret_key == "[REDACTED]"
      assert sanitized.hosted_invoice_url == "[REDACTED]"
      assert sanitized.nested.token == "[REDACTED]"
      assert sanitized.nested.url == "[REDACTED]"
      assert length(Telemetry.metrics()) == 3
    end
  end

  describe "account deletion lifecycle guard" do
    test "vetoes account deletion while a live subscription exists and allows once ended" do
      previous = GoodBase.Hooks.runtime()
      on_exit(fn -> :persistent_term.put(GoodBase.Hooks, previous) end)

      rt =
        Runtime.build!(
          sources: [
            AccountLifecycle.Invitation,
            AccountLifecycle.MemberEvents,
            AccountLifecycle.Operations
          ],
          providers: [Lifecycle]
        )

      :persistent_term.put(GoodBase.Hooks, rt)

      owner = user_fixture()
      {:ok, account} = Accounts.create_account_with_owner(%{name: "Paying Org"}, owner)
      {:ok, scope} = Authorization.load_scope(Scope.for_user(owner), account)

      customer =
        %Customer{}
        |> Customer.changeset(%{
          account_id: account.id,
          provider_customer_id: "cus_del_1",
          livemode: false
        })
        |> Repo.insert!()

      sub =
        %Subscription{}
        |> Subscription.changeset(%{
          account_id: account.id,
          customer_id: customer.id,
          provider_subscription_id: "sub_del_1",
          livemode: false,
          plan_key: "team",
          status: :active,
          provider_status: "active"
        })
        |> Repo.insert!()

      assert {:error, :active_subscription} = Accounts.delete_account(scope, account)
      assert Repo.reload(account) != nil

      sub
      |> Subscription.changeset(%{status: :ended, provider_status: "canceled"})
      |> Repo.update!()

      assert {:ok, _deleted} = Accounts.delete_account(scope, account)
      refute Repo.reload(account)
    end
  end
end
