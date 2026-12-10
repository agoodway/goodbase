defmodule GoodBase.SupportWeb.Admin.TicketsLiveTest do
  use GoodBase.SupportWeb.ConnCase, async: false

  import GoodBase.AccountsFixtures
  import GoodBase.SupportFixtures
  import Phoenix.LiveViewTest

  alias GoodBase.Accounts.Scope
  alias GoodBase.Support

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
    assert has_element?(view, "#admin-ticket-visitor-context")
    assert html =~ "https://example.com/pricing"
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
end
