defmodule GoodBase.SupportWeb.DashboardSupportLiveTest do
  use GoodBase.SupportWeb.ConnCase, async: false

  import GoodBase.AccountsFixtures
  import GoodBase.SupportFixtures
  import Phoenix.LiveViewTest

  alias GoodBase.Accounts.Scope
  alias GoodBase.Authorization
  alias GoodBase.Storage
  alias GoodBase.Support
  alias GoodBase.Support.{PubSub, ReportedContext}
  alias GoodBase.Support.Storage.Attachments

  setup :enable_support_web_hooks

  test "member creates a ticket, filters tickets, views detail, replies, and never sees internal notes" do
    superadmin_scope = Scope.for_user(superadmin_fixture())
    %{account: account, user: member, scope: member_scope} = scoped_member_fixture(:member)

    other_member = user_fixture()
    account_user_fixture(other_member, account, :member)
    {:ok, other_scope} = Authorization.load_scope(Scope.for_user(other_member), account)

    {:ok, other_ticket} =
      Support.create_ticket_from_dashboard(other_scope, %{
        subject: "Other person's secret ticket",
        description: "Private"
      })

    conn = log_in_user(build_conn(), member)
    {:ok, view, _html} = live(conn, "/dashboard/accounts/#{account.slug}/support")

    assert has_element?(view, "#dashboard-support-page")
    refute render(view) =~ other_ticket.subject

    # Open New ticket dialog and submit
    view |> element("#dashboard-new-ticket-button") |> render_click()
    assert has_element?(view, "#dashboard-new-ticket-dialog")

    {:ok, show_view, html} =
      view
      |> form("#dashboard-new-ticket-form",
        ticket: %{subject: "API rate limit", priority: "high", description: "Getting 429s"}
      )
      |> render_submit()
      |> follow_redirect(conn)

    assert html =~ "API rate limit"
    assert html =~ "Getting 429s"

    [ticket] = Support.list_customer_tickets(member_scope) |> elem(1)

    # Admin posts an internal note and a public reply
    {:ok, _, _} =
      Support.reply_to_ticket_as_admin(superadmin_scope, ticket.id, %{body: "TOP SECRET NOTE"},
        visibility: :internal
      )

    {:ok, _, _} =
      Support.reply_to_ticket_as_admin(
        superadmin_scope,
        ticket.id,
        %{body: "We raised your limit"},
        visibility: :public
      )

    rendered = render(show_view)
    assert rendered =~ "We raised your limit"
    refute rendered =~ "TOP SECRET NOTE"

    # Member replies on ticket
    show_view
    |> form("#customer-ticket-reply-form", reply: %{body: "Thanks, confirmed working!"})
    |> render_submit()

    assert render(show_view) =~ "Thanks, confirmed working!"

    # Member cannot open other member's ticket
    assert_error_sent 404, fn ->
      get(conn, "/dashboard/accounts/#{account.slug}/support/tickets/#{other_ticket.id}")
    end
  end

  test "account admin with support:manage sees all tickets for their account" do
    %{account: account, user: admin} = scoped_member_fixture(:admin)
    member = user_fixture()
    account_user_fixture(member, account, :member)
    {:ok, member_scope} = Authorization.load_scope(Scope.for_user(member), account)

    {:ok, ticket} =
      Support.create_ticket_from_dashboard(member_scope, %{
        subject: "Team member ticket",
        description: "Details"
      })

    {:ok, view, _html} =
      build_conn()
      |> log_in_user(admin)
      |> live("/dashboard/accounts/#{account.slug}/support")

    assert render(view) =~ ticket.subject
  end

  test "clicking Open in widget on a recent chat broadcasts to the user's widget topic" do
    %{account: account, user: member, scope: member_scope} = scoped_member_fixture(:member)
    {:ok, session} = Support.get_or_create_session(member_scope)
    PubSub.subscribe(PubSub.user_widget_topic(member.id))

    {:ok, view, _html} =
      build_conn()
      |> log_in_user(member)
      |> live("/dashboard/accounts/#{account.slug}/support")

    view |> element("#dashboard-open-chat-#{session.id}") |> render_click()

    session_id = session.id
    assert_receive {:open_session, ^session_id}
  end

  test "dashboard ticket form captures Where did this happen?, role, diagnostic ID, and explicit screenshot preview" do
    %{account: account, user: owner, scope: owner_scope} = scoped_member_fixture(:owner)
    conn = log_in_user(build_conn(), owner)

    {:ok, view, _html} = live(conn, "/dashboard/accounts/#{account.slug}/support")
    view |> element("#dashboard-new-ticket-button") |> render_click()
    assert has_element?(view, "#dashboard-new-ticket-dialog")

    png = <<137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13>>

    upload =
      file_input(view, "#dashboard-new-ticket-form", :attachments, [
        %{name: "api-keys-error.png", content: png, type: "image/png"},
        %{name: "trace.txt", content: "status=500\n", type: "text/plain"}
      ])

    assert render_upload(upload, "api-keys-error.png") =~ "api-keys-error.png"
    assert render_upload(upload, "trace.txt") =~ "trace.txt"

    {:ok, show_view, html} =
      view
      |> form("#dashboard-new-ticket-form",
        ticket: %{
          subject: "Key rotation issue",
          priority: "high",
          reported_location: "API keys page",
          description: "Rotation failed with 500"
        }
      )
      |> render_submit()
      |> follow_redirect(conn)

    assert has_element?(show_view, "#customer-ticket-location")
    assert has_element?(show_view, "#customer-ticket-attachments")
    assert html =~ "API keys page"
    assert html =~ "api-keys-error.png"
    assert html =~ "trace.txt"

    {:ok, [ticket]} = Support.list_customer_tickets(owner_scope)
    assert ticket.reported_context["submission_source"] == "dashboard_support"
    assert ticket.reported_context["reported_location"] == "API keys page"
    assert ticket.reported_context["account_roles"] == ["Owner"]
    assert is_binary(ticket.reported_context["diagnostic_id"])

    assert Enum.sort(Enum.map(ticket.reported_context["attachments"], & &1["filename"])) ==
             ["api-keys-error.png", "trace.txt"]
  end

  test "customer replies with attachments and receives public admin attachments live without seeing internal note files" do
    superadmin = superadmin_fixture()
    superadmin_scope = Scope.for_user(superadmin)
    %{account: account, user: member, scope: member_scope} = scoped_member_fixture(:member)

    {:ok, ticket} =
      Support.create_ticket_from_dashboard(member_scope, %{
        subject: "Webhook retries",
        description: "Seeing failed deliveries"
      })

    conn = log_in_user(build_conn(), member)

    {:ok, show_view, _html} =
      live(conn, "/dashboard/accounts/#{account.slug}/support/tickets/#{ticket.id}")

    # Customer sends an attachment-only reply with a PDF
    reply_upload =
      file_input(show_view, "#customer-ticket-reply-form", :reply_attachments, [
        %{name: "webhook-dump.pdf", content: "%PDF-1.4\nbody", type: "application/pdf"}
      ])

    assert render_upload(reply_upload, "webhook-dump.pdf") =~ "webhook-dump.pdf"

    show_view
    |> form("#customer-ticket-reply-form", reply: %{body: ""})
    |> render_submit()

    rendered = render(show_view)
    assert rendered =~ "Attached a file."
    assert rendered =~ "webhook-dump.pdf"

    # Admin sends a public reply with an unscoped attachment + an internal note with an unscoped attachment
    {:ok, rep_pdf} =
      Storage.upload_unscoped_file(
        Attachments,
        %{
          binary: "%PDF-1.4\nfix",
          filename: "retry-playbook.pdf",
          content_type: "application/pdf"
        },
        scope: superadmin_scope
      )

    {:ok, internal_log} =
      Storage.upload_unscoped_file(
        Attachments,
        %{
          binary: "internal secret",
          filename: "internal-runbook.txt",
          content_type: "text/plain"
        },
        scope: superadmin_scope
      )

    {:ok, _, _} =
      Support.reply_to_ticket_as_admin(
        superadmin_scope,
        ticket.id,
        %{
          body: "Internal only",
          attachments: [ReportedContext.format_attachment(internal_log)]
        },
        visibility: :internal
      )

    {:ok, _, _} =
      Support.reply_to_ticket_as_admin(
        superadmin_scope,
        ticket.id,
        %{
          body: "Follow the attached playbook",
          attachments: [ReportedContext.format_attachment(rep_pdf)]
        },
        visibility: :public
      )

    after_admin = render(show_view)
    assert after_admin =~ "Follow the attached playbook"
    assert after_admin =~ "retry-playbook.pdf"
    refute after_admin =~ "Internal only"
    refute after_admin =~ "internal-runbook.txt"
    assert {:error, :not_found} = Storage.get_file(member_scope, internal_log.id)
  end
end
