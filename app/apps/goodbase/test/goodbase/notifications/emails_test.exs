defmodule GoodBase.Notifications.EmailsTest do
  # Not async: one test swaps the mailer adapter.
  use GoodBase.DataCase, async: false

  @moduletag :capture_log

  import Swoosh.TestAssertions
  import GoodBase.AccountsFixtures
  import GoodBase.AuthorizationFixtures
  import GoodBase.NotificationsFixtures

  alias GoodBase.Accounts.AccountUser
  alias GoodBase.Authorization.RolePermission
  alias GoodBase.Notifications
  alias GoodBase.Notifications.{DeliverJob, Emails, Notification}
  alias GoodBase.NotificationsFixtures.FailingMailerAdapter

  setup do
    %{user: user, account: account} = member_with_template_role("member")
    %{user: user, account: account}
  end

  # Fixtures send confirmation emails; drop them before asserting on mail.
  defp flush_emails do
    receive do
      {:email, _} -> flush_emails()
    after
      0 -> :ok
    end
  end

  defp notify!(account, kind, user) do
    flush_emails()
    {:ok, 1} = Notifications.notify(account.id, kind, [user.id], params: %{"n" => 3})
    Repo.one!(from n in Notification, where: n.user_id == ^user.id and n.kind == ^kind)
  end

  test "an override without links still gets the settings and unsubscribe footer", ctx do
    {:ok, _} =
      GoodBase.EmailTemplates.save(
        "notifications:immediate",
        %{"text_body" => "Just {{ notification.title }}", "html_body" => "<p>Just it</p>"},
        superadmin_fixture()
      )

    n = notify!(ctx.account, "fixture:ping", ctx.user)
    assert {:ok, :sent} = Emails.deliver(n.id)

    unsubscribe = "https://example.test/unsubscribe/#{ctx.user.id}/#{ctx.account.id}/fixture:ping"

    assert_email_sent(fn email ->
      assert email.text_body =~ ~r/\AJust Ping 3\n/
      assert email.text_body =~ "Stop these emails: #{unsubscribe}"
      assert email.html_body =~ ~r/<p>Just it<\/p>\s*<\/div>\s*<hr>/
      assert email.html_body =~ ~s(href="#{unsubscribe}")
    end)
  end

  test "sends once, with the title, footer links and unsubscribe headers", ctx do
    n = notify!(ctx.account, "fixture:ping", ctx.user)

    assert {:ok, :sent} = Emails.deliver(n.id)

    assert_email_sent(fn email ->
      assert email.to == [{"", ctx.user.email}]
      assert email.subject == "Ping 3"
      assert email.text_body =~ "https://example.test/dashboard/accounts/#{ctx.account.slug}"
      assert email.text_body =~ "Change them: https://example.test/settings/#{ctx.account.slug}"

      unsubscribe =
        "https://example.test/unsubscribe/#{ctx.user.id}/#{ctx.account.id}/fixture:ping"

      assert email.text_body =~ "Stop these emails: #{unsubscribe}"
      assert email.headers["List-Unsubscribe"] == "<#{unsubscribe}>"
      assert email.headers["List-Unsubscribe-Post"] == "List-Unsubscribe=One-Click"
    end)

    assert %{email_sent_at: %DateTime{}, email_attempts: 1, email_lease_until: nil} =
             Repo.reload(n)

    assert {:ok, :already_done} = Emails.deliver(n.id)
    refute_email_sent()
  end

  test "an unconfirmed user is skipped" do
    account = account_fixture()
    user = unconfirmed_user_fixture()
    account_user_fixture(user, account)
    n = notify!(account, "fixture:ping", user)

    assert {:ok, :skipped} = Emails.deliver(n.id)
    assert Repo.reload(n).email_skip_reason == :unconfirmed_email
    refute_email_sent()
  end

  test "a row older than a day is skipped as expired", ctx do
    n =
      notification_fixture(ctx.user, ctx.account, %{
        email: :immediate,
        inserted_at: DateTime.add(DateTime.utc_now(), -25, :hour)
      })

    flush_emails()

    assert {:ok, :skipped} = Emails.deliver(n.id)
    assert Repo.reload(n).email_skip_reason == :expired
    refute_email_sent()
  end

  test "a member removed after notify is skipped as ineligible", ctx do
    n = notify!(ctx.account, "fixture:ping", ctx.user)

    Repo.delete_all(
      from au in AccountUser,
        where: au.user_id == ^ctx.user.id and au.account_id == ^ctx.account.id
    )

    assert {:ok, :skipped} = Emails.deliver(n.id)
    assert Repo.reload(n).email_skip_reason == :ineligible
    refute_email_sent()
  end

  test "a member who lost the kind's permission is skipped and keeps the inbox row" do
    %{user: user, account: account, role: role} =
      member_with_custom_role(permissions: ["fixture:restricted"])

    n = notify!(account, "fixture:restricted_ping", user)
    Repo.delete_all(from rp in RolePermission, where: rp.role_id == ^role.id)

    assert {:ok, :skipped} = Emails.deliver(n.id)
    assert Repo.reload(n).email_skip_reason == :ineligible
    refute_email_sent()

    scope = account_scope_fixture(user, account)
    assert {:ok, [%{notification: %{id: id}}]} = Notifications.list_notifications(scope)
    assert id == n.id
  end

  describe "with a failing mailer" do
    setup do
      original = Application.get_env(:goodbase, GoodBase.Mailer)
      on_exit(fn -> Application.put_env(:goodbase, GoodBase.Mailer, original) end)

      Application.put_env(
        :goodbase,
        GoodBase.Mailer,
        Keyword.put(original, :adapter, FailingMailerAdapter)
      )
    end

    test "frees the lease to retry, then fails on the fifth attempt", ctx do
      n = notify!(ctx.account, "fixture:ping", ctx.user)

      assert {:error, :send_failed} = Emails.deliver(n.id)
      assert %{email_attempts: 1, email_lease_until: nil, email_failed_at: nil} = Repo.reload(n)

      for _ <- 2..4, do: assert({:error, :send_failed} = Emails.deliver(n.id))
      assert {:ok, :failed} = Emails.deliver(n.id)
      assert %{email_attempts: 5, email_failed_at: %DateTime{}} = Repo.reload(n)
      assert {:ok, :already_done} = Emails.deliver(n.id)
    end

    test "the job raises so PgFlow retries", ctx do
      n = notify!(ctx.account, "fixture:ping", ctx.user)
      assert_raise RuntimeError, ~r/to retry/, fn -> DeliverJob.run(%{"ids" => [n.id]}) end
    end
  end

  test "the job announces unread in-app rows and sends their email", ctx do
    scope = account_scope_fixture(ctx.user, ctx.account)
    :ok = Notifications.subscribe(scope)
    n = notify!(ctx.account, "fixture:ping", ctx.user)
    gone = Ecto.UUID.generate()

    assert %{"sent" => 1} = DeliverJob.run(%{"ids" => [n.id, gone]})
    assert_receive {:notification, id}
    assert id == n.id
    assert_email_sent(subject: "Ping 3")
  end

  test "the job does not announce an in-app off row", ctx do
    scope = account_scope_fixture(ctx.user, ctx.account)

    {:ok, _} =
      Notifications.update_preferences(scope, [
        %{kind: "fixture:ping", channel: :in_app, delivery: :off}
      ])

    :ok = Notifications.subscribe(scope)
    n = notify!(ctx.account, "fixture:ping", ctx.user)

    DeliverJob.run(%{"ids" => [n.id]})
    refute_receive {:notification, _}
  end
end
