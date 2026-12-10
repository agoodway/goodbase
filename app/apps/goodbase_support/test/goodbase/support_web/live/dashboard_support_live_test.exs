defmodule GoodBase.SupportWeb.DashboardSupportLiveTest do
  use GoodBase.SupportWeb.ConnCase, async: false

  import GoodBase.AccountsFixtures
  import GoodBase.SupportFixtures
  import Phoenix.LiveViewTest

  alias GoodBase.Accounts.Scope
  alias GoodBase.Authorization
  alias GoodBase.Support
  alias GoodBase.Support.PubSub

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
end
