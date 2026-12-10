defmodule GoodBase.SupportWeb.Admin.ChatsLiveTest do
  use GoodBase.SupportWeb.ConnCase, async: false

  import GoodBase.AccountsFixtures
  import GoodBase.SupportFixtures
  import Phoenix.LiveViewTest

  alias GoodBase.Repo
  alias GoodBase.Support
  alias GoodBase.Support.Session

  setup :enable_support_web_hooks

  test "non-superadmin receives 404 on /admin/support/chats routes" do
    user = user_fixture()
    session = session_fixture()
    conn = log_in_user(build_conn(), user)

    assert_error_sent 404, fn -> get(conn, "/admin/support/chats") end
    assert_error_sent 404, fn -> get(conn, "/admin/support/chats/#{session.id}") end
  end

  test "superadmin views live chats, takes over from bot, replies, adds internal note, and creates linked ticket" do
    superadmin = superadmin_fixture()
    conn = log_in_user(build_conn(), superadmin)

    session =
      session_fixture(%{
        responder_mode: :bot,
        status: :waiting_on_support,
        visitor_email: "buyer@example.com",
        visitor_context: %{"start_path" => "/pricing"}
      })

    _msg = message_fixture(session, %{body: "Can I get a custom plan?"})

    {:ok, index_view, html} = live(conn, "/admin/support/chats")
    assert has_element?(index_view, "#admin-support-chats-page")
    assert html =~ session.short_code
    assert html =~ "buyer@example.com"

    {:ok, show_view, html} = live(conn, "/admin/support/chats/#{session.id}")
    assert html =~ "Can I get a custom plan?"
    assert has_element?(show_view, "#admin-chat-take-over")

    # Take over from bot
    show_view |> element("#admin-chat-take-over") |> render_click()
    assert Repo.get!(Session, session.id).responder_mode == :human
    assert has_element?(show_view, "#admin-chat-hand-to-bot")

    # Post internal note and public reply
    show_view
    |> form("#admin-chat-reply-form",
      reply: %{visibility: "internal", body: "Offer 20% annual discount"}
    )
    |> render_submit()

    assert render(show_view) =~ "Offer 20% annual discount"

    show_view
    |> form("#admin-chat-reply-form",
      reply: %{visibility: "public", body: "Happy to set up a custom plan!"}
    )
    |> render_submit()

    assert render(show_view) =~ "Happy to set up a custom plan!"

    # Create ticket from chat
    show_view |> element("#admin-chat-new-ticket") |> render_click()
    assert has_element?(show_view, "#admin-chat-create-ticket-dialog")

    show_view
    |> form("#admin-chat-create-ticket-form",
      ticket: %{
        subject: "Custom plan quote",
        priority: "high",
        description: "Customer requested custom plan pricing"
      }
    )
    |> render_submit()

    [ticket] = Support.list_session_tickets(session.id)
    assert ticket.source == :chat_admin
    assert render(show_view) =~ "Custom plan quote"
    assert render(show_view) =~ "SUP-#{ticket.number}"

    # Close and reopen chat
    show_view |> element("#admin-chat-close") |> render_click()
    assert Repo.get!(Session, session.id).status == :closed
    show_view |> element("#admin-chat-reopen") |> render_click()
    assert Repo.get!(Session, session.id).status == :open
  end
end
