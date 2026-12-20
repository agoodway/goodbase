defmodule GoodBase.Support.NotificationsAndEmailsTest do
  use GoodBase.Support.DataCase, async: false

  import GoodBase.AccountsFixtures
  import GoodBase.SupportFixtures
  import Swoosh.TestAssertions

  alias GoodBase.Accounts.Scope
  alias GoodBase.EmailTemplates.Catalog, as: EmailCatalog
  alias GoodBase.Notifications.Catalog, as: NotifCatalog
  alias GoodBase.Notifications.Notification
  alias GoodBase.Support
  alias GoodBase.Support.{EmailTemplates, Notifications}

  setup do
    prev_alert = Application.fetch_env(:goodbase_support, :admin_alert_email)

    on_exit(fn ->
      case prev_alert do
        {:ok, val} -> Application.put_env(:goodbase_support, :admin_alert_email, val)
        :error -> Application.delete_env(:goodbase_support, :admin_alert_email)
      end
    end)

    Application.put_env(:goodbase_support, :admin_alert_email, "ops@example.com")
    :ok
  end

  test "all support email templates validate strictly against their sample data" do
    assert :ok == EmailCatalog.validate!()
    assert :ok == NotifCatalog.validate!()

    for template <- EmailTemplates.templates() do
      parts = GoodBase.EmailTemplates.render(template.key, template.sample)
      assert is_binary(parts.subject) and parts.subject != ""
      assert is_binary(parts.text_body) and parts.text_body != ""
      assert is_binary(parts.html_body) and parts.html_body != ""
    end
  end

  test "account member ticket reply creates an in-app notification without sending a duplicate guest email" do
    admin_scope = Scope.for_user(superadmin_fixture())
    %{account: account, user: member, scope: member_scope} = scoped_member_fixture(:member)
    flush_emails()

    {:ok, ticket} =
      Support.create_ticket_from_dashboard(member_scope, %{
        subject: "Slow dashboard",
        description: "Takes 5s to load"
      })

    assert_email_sent(to: member.email, subject: "[SUP-#{ticket.number}] Slow dashboard")
    assert_email_sent(to: "ops@example.com")

    {:ok, _reply, _ticket} =
      Support.reply_to_ticket_as_admin(admin_scope, ticket.id, %{body: "Looking into this now"},
        visibility: :public
      )

    # No direct support:ticket_reply email (notifications system handles member email)
    refute_email_sent(to: member.email, subject: "Re: [SUP-#{ticket.number}] Slow dashboard")

    [notif] =
      Repo.all(
        from n in Notification,
          where:
            n.account_id == ^account.id and n.user_id == ^member.id and
              n.kind == "support:ticket_replied"
      )

    rendered = Notifications.render(notif, member_scope)
    assert rendered.title =~ "SUP-#{ticket.number}"
    assert rendered.path == "/dashboard/accounts/#{account.slug}/support/tickets/#{ticket.id}"

    # Other member without support:manage gets path: nil
    other = user_fixture()
    account_user_fixture(other, account, :member)
    {:ok, other_scope} = GoodBase.Authorization.load_scope(Scope.for_user(other), account)
    assert Notifications.render(notif, other_scope).path == nil
  end

  test "anonymous ticket reply and resolution deliver direct guest emails; internal notes send nothing" do
    admin_scope = Scope.for_user(superadmin_fixture())
    flush_emails()

    {:ok, ticket} =
      Support.create_ticket_from_admin(admin_scope, %{
        subject: "Guest login help",
        description: "Cannot reset password",
        requester_email: "guest@example.com"
      })

    assert_email_sent(to: "guest@example.com", subject: "[SUP-#{ticket.number}] Guest login help")
    assert_email_sent(to: "ops@example.com")

    {:ok, _note, _} =
      Support.reply_to_ticket_as_admin(admin_scope, ticket.id, %{body: "Internal check"},
        visibility: :internal
      )

    refute_email_sent(to: "guest@example.com")

    {:ok, _reply, _} =
      Support.reply_to_ticket_as_admin(admin_scope, ticket.id, %{body: "Try this link"},
        visibility: :public
      )

    assert_email_sent(
      to: "guest@example.com",
      subject: "Re: [SUP-#{ticket.number}] Guest login help"
    )

    {:ok, _resolved, _} = Support.update_ticket(admin_scope, ticket.id, %{status: :resolved})

    assert_email_sent(
      to: "guest@example.com",
      subject: "Resolved: [SUP-#{ticket.number}] Guest login help"
    )
  end

  defp flush_emails do
    receive do
      {:email, _} -> flush_emails()
    after
      0 -> :ok
    end
  end
end
