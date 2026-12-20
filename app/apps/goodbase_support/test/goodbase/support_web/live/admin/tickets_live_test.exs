defmodule GoodBase.SupportWeb.Admin.TicketsLiveTest do
  use GoodBase.SupportWeb.ConnCase, async: false

  import GoodBase.AccountsFixtures
  import GoodBase.SupportFixtures
  import Phoenix.LiveViewTest

  alias GoodBase.Accounts.Scope
  alias GoodBase.Repo
  alias GoodBase.Storage
  alias GoodBase.Support
  alias GoodBase.Support.ReportedContext
  alias GoodBase.Support.Storage.{Attachments, Screenshots}

  setup :enable_support_web_hooks

  test "non-superadmin receives 404 on /admin/support routes" do
    user = user_fixture()
    ticket = ticket_fixture()
    conn = log_in_user(build_conn(), user)

    assert_error_sent 404, fn -> get(conn, "/admin/support") end
    assert_error_sent 404, fn -> get(conn, "/admin/support/tickets/#{ticket.id}") end
  end

  test "superadmin creates standalone ticket, filters with LiveFilter, posts public and internal notes, and updates status" do
    superadmin = superadmin_fixture()
    conn = log_in_user(build_conn(), superadmin)

    {:ok, index_view, _html} = live(conn, "/admin/support")
    assert has_element?(index_view, "#admin-support-tickets-page")

    # Unoffered LiveFilter operator in URL does not crash
    {:ok, _filtered_view, _html} = live(conn, "/admin/support?status=neq.closed")

    index_view |> element("#admin-new-ticket-button") |> render_click()
    assert has_element?(index_view, "#admin-new-ticket-dialog")

    {:ok, show_view, html} =
      index_view
      |> form("#admin-new-ticket-form",
        ticket: %{
          requester_email: "vip@example.com",
          subject: "Enterprise SSO setup",
          priority: "urgent",
          description: "Needs SAML metadata"
        }
      )
      |> render_submit()
      |> follow_redirect(conn)

    assert html =~ "Enterprise SSO setup"
    assert html =~ "vip@example.com"

    # Post internal note and public reply
    show_view
    |> form("#admin-ticket-reply-form",
      reply: %{visibility: "internal", body: "Check IdP cert expiry"}
    )
    |> render_submit()

    assert render(show_view) =~ "Check IdP cert expiry"
    assert render(show_view) =~ "Internal note"

    show_view
    |> form("#admin-ticket-reply-form",
      reply: %{visibility: "public", body: "Sent SAML metadata over email"}
    )
    |> render_submit()

    assert render(show_view) =~ "Sent SAML metadata over email"

    # Update status to resolved
    show_view
    |> form("#admin-ticket-controls-form",
      ticket: %{status: "resolved", priority: "high", assigned_admin_id: superadmin.id}
    )
    |> render_submit()

    assert render(show_view) =~ "Status changed from Open to Resolved"
  end

  test "ticket detail renders linked chat transcript and visitor context when created from chat" do
    superadmin = superadmin_fixture()
    admin_scope = Scope.for_user(superadmin)

    session =
      session_fixture(%{
        visitor_email: "chat@example.com",
        visitor_context: %{
          "landing_page" => "https://example.com/pricing",
          "utm_source" => "docs"
        }
      })

    _msg = message_fixture(session, %{body: "Need enterprise quote"})

    {:ok, ticket, _} =
      Support.create_ticket_from_chat({:admin, admin_scope}, session.id, %{
        subject: "Enterprise quote",
        description: "Requested pricing"
      })

    {:ok, view, html} =
      build_conn()
      |> log_in_user(superadmin)
      |> live("/admin/support/tickets/#{ticket.id}")

    assert has_element?(view, "#admin-ticket-linked-chat")
    assert html =~ "Need enterprise quote"
    assert has_element?(view, "#admin-ticket-reported-context")
    assert html =~ "https://example.com/pricing"
  end

  test "ticket detail renders Reported context panel with role, location, browser/OS, diagnostic ID, screenshots, and user/account links" do
    superadmin = superadmin_fixture()
    %{scope: member_scope} = scoped_member_fixture(:admin)

    png_path =
      Path.join(System.tmp_dir!(), "support-test-#{System.unique_integer([:positive])}.png")

    File.write!(png_path, <<137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13>>)
    on_exit(fn -> File.rm(png_path) end)

    {:ok, stored} =
      Storage.upload_file(
        member_scope,
        Screenshots,
        %{path: png_path, filename: "billing-bug.png", content_type: "image/png"}
      )

    {:ok, ticket} =
      Support.create_ticket_from_dashboard(member_scope, %{
        subject: "Invoice download fails",
        description: "Clicking download gives an error",
        reported_location: "Billing settings",
        user_agent:
          "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 Chrome/131.0.0.0 Safari/537.36",
        diagnostic_id: "diag-req-42",
        attachments: [ReportedContext.format_attachment(stored)]
      })

    {:ok, view, html} =
      build_conn()
      |> log_in_user(superadmin)
      |> live("/admin/support/tickets/#{ticket.id}")

    assert has_element?(view, "#admin-ticket-reported-context")
    assert has_element?(view, "#admin-ticket-user-link")
    assert has_element?(view, "#admin-ticket-account-link")
    assert has_element?(view, "#admin-ticket-reported-context-diagnostic-link")
    assert has_element?(view, "#admin-ticket-reported-context-copy-diagnostic-id")
    assert has_element?(view, "#admin-ticket-reported-context-screenshots")

    assert html =~ "Support portal"
    assert html =~ "Billing settings"
    assert html =~ "Admin"
    assert html =~ "Chrome on macOS"
    assert html =~ "diag-req-42"
    assert html =~ "billing-bug.png"
  end

  test "an attachment of 1 GB or more shows its size in GB to the admin and the customer" do
    %{user: customer, account: account, scope: scope} = scoped_member_fixture(:admin)

    path = Path.join(System.tmp_dir!(), "support-test-#{System.unique_integer([:positive])}.pdf")
    File.write!(path, "%PDF-1.4\n%%EOF")
    on_exit(fn -> File.rm(path) end)

    {:ok, stored} =
      Storage.upload_file(
        scope,
        Attachments,
        %{path: path, filename: "backup.pdf", content_type: "application/pdf"}
      )

    stored = Repo.update!(Ecto.Changeset.change(stored, byte_size: 1_610_612_736))

    {:ok, ticket} =
      Support.create_ticket_from_dashboard(scope, %{
        subject: "Large backup",
        description: "See the file",
        attachments: [ReportedContext.format_attachment(stored)]
      })

    {:ok, admin_view, _html} =
      build_conn()
      |> log_in_user(superadmin_fixture())
      |> live("/admin/support/tickets/#{ticket.id}")

    assert has_element?(admin_view, "#admin-ticket-reported-context-screenshots", "1.5 GB")

    {:ok, customer_view, _html} =
      build_conn()
      |> log_in_user(customer)
      |> live("/dashboard/accounts/#{account.slug}/support/tickets/#{ticket.id}")

    assert has_element?(customer_view, "#customer-ticket-attachments", "1.5 GB")
  end

  test "filters tickets by assigned_admin_id and account_id and ignores invalid UUIDs" do
    admin_a = superadmin_fixture()
    admin_b = superadmin_fixture()
    account_a = account_fixture(%{name: "Alpha Corp"})
    account_b = account_fixture(%{name: "Beta Labs"})

    ticket_a =
      ticket_fixture(%{
        subject: "Alpha ticket",
        account_id: account_a.id,
        assigned_admin_id: admin_a.id
      })

    ticket_b =
      ticket_fixture(%{
        subject: "Beta ticket",
        account_id: account_b.id,
        assigned_admin_id: admin_b.id
      })

    conn = log_in_user(build_conn(), admin_a)

    {:ok, _view, by_admin} =
      live(conn, "/admin/support?assigned_admin_id=eq.#{admin_a.id}")

    assert by_admin =~ ticket_a.subject
    refute by_admin =~ ticket_b.subject

    {:ok, _view, by_account} =
      live(conn, "/admin/support?account_id=eq.#{account_b.id}")

    assert by_account =~ ticket_b.subject
    refute by_account =~ ticket_a.subject

    # Malformed UUID in query string does not crash
    {:ok, _view, invalid_html} =
      live(conn, "/admin/support?assigned_admin_id=eq.not-a-uuid&account_id=eq.bad")

    assert invalid_html =~ ticket_a.subject
    assert invalid_html =~ ticket_b.subject
  end

  test "superadmin attaches files when creating a ticket and posting public or internal ticket replies without leaking internal files" do
    superadmin = superadmin_fixture()
    admin_scope = Scope.for_user(superadmin)
    %{account: account, scope: member_scope} = scoped_member_fixture(:owner)
    conn = log_in_user(build_conn(), superadmin)

    {:ok, index_view, _html} = live(conn, "/admin/support")
    index_view |> element("#admin-new-ticket-button") |> render_click()

    png = <<137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13>>

    ticket_upload =
      file_input(index_view, "#admin-new-ticket-form", :attachments, [
        %{name: "onboarding-check.pdf", content: "%PDF-1.4\ncheck", type: "application/pdf"}
      ])

    assert render_upload(ticket_upload, "onboarding-check.pdf") =~ "onboarding-check.pdf"

    {:ok, show_view, html} =
      index_view
      |> form("#admin-new-ticket-form",
        ticket: %{
          requester_email: member_scope.user.email,
          account_id: account.id,
          subject: "SAML migration",
          priority: "high",
          description: "Attached checklist for migration"
        }
      )
      |> render_submit()
      |> follow_redirect(conn)

    assert html =~ "onboarding-check.pdf"
    assert has_element?(show_view, "#admin-ticket-composer")

    # Public reply with screenshot + PDF
    public_upload =
      file_input(show_view, "#admin-ticket-reply-form", :reply_attachments, [
        %{name: "saml-step.png", content: png, type: "image/png"},
        %{name: "saml-guide.pdf", content: "%PDF-1.4\nguide", type: "application/pdf"}
      ])

    assert render_upload(public_upload, "saml-step.png") =~ "saml-step.png"
    assert render_upload(public_upload, "saml-guide.pdf") =~ "saml-guide.pdf"

    show_view
    |> form("#admin-ticket-reply-form", reply: %{visibility: "public", body: ""})
    |> render_submit()

    rendered = render(show_view)
    assert rendered =~ "Attached 2 files."
    assert rendered =~ "saml-step.png"
    assert rendered =~ "saml-guide.pdf"

    # Internal note with private trace file stays unscoped (account_id: nil)
    internal_upload =
      file_input(show_view, "#admin-ticket-reply-form", :reply_attachments, [
        %{name: "internal-trace.txt", content: "secret trace", type: "text/plain"}
      ])

    render_upload(internal_upload, "internal-trace.txt")

    show_view
    |> form("#admin-ticket-reply-form",
      reply: %{visibility: "internal", body: "Internal diagnostics"}
    )
    |> render_submit()

    assert render(show_view) =~ "internal-trace.txt"

    {:ok, [ticket]} = Support.list_admin_tickets(admin_scope, account_id: account.id)
    {:ok, entries} = Support.list_admin_ticket_entries(admin_scope, ticket.id)
    internal_entry = Enum.find(entries, &(&1.visibility == :internal))

    assert [%{"file_id" => internal_file_id}] = internal_entry.metadata["attachments"]
    assert {:ok, stored_internal} = Storage.get_file_admin(internal_file_id)
    assert is_nil(stored_internal.account_id)
    assert {:error, :not_found} = Storage.get_file(member_scope, internal_file_id)
    assert {:error, :unauthorized} = Storage.url(member_scope, stored_internal)
  end
end
