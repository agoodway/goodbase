defmodule GoodBase.SupportWeb.WidgetLiveTest do
  use GoodBase.SupportWeb.ConnCase, async: false

  import GoodBase.AccountsFixtures
  import GoodBase.SupportFixtures
  import Phoenix.LiveViewTest

  alias GoodBase.Accounts.Scope
  alias GoodBase.Support
  alias GoodBase.Support.{PubSub, VisitorToken}
  alias GoodBase.SupportWeb.WidgetLive

  setup :enable_support_web_hooks

  test "anonymous visitor opens sticky widget on /, chats, persists across reload, captures email, and creates ticket" do
    conn = get(build_conn(), "/")
    html = html_response(conn, 200)
    assert html =~ ~s|id="support-widget-launcher"|
    assert html =~ "data-phx-session"

    visitor_token = get_session(conn, VisitorToken.session_key())
    assert is_binary(visitor_token)

    widget_conn =
      conn
      |> recycle()
      |> init_test_session(%{VisitorToken.session_key() => visitor_token})

    {:ok, view, _html} =
      live_isolated(widget_conn, WidgetLive, session: %{"start_path" => "/"})

    assert has_element?(view, "#support-widget-launcher")
    refute has_element?(view, "#support-widget-panel")

    view |> element("#support-widget-launcher") |> render_click()
    assert has_element?(view, "#support-widget-panel")

    view
    |> form("#support-widget-message-form", message: %{body: "Hello from anon"})
    |> render_submit()

    assert render(view) =~ "Hello from anon"
    assert has_element?(view, "#support-widget-email-form")

    # Reload with the same visitor session restores the message
    {:ok, reloaded, _} =
      live_isolated(widget_conn, GoodBase.SupportWeb.WidgetLive, session: %{"start_path" => "/"})

    reloaded |> element("#support-widget-launcher") |> render_click()
    assert render(reloaded) =~ "Hello from anon"

    # Creating a ticket without email shows error notice
    reloaded |> element("#support-widget-new-ticket") |> render_click()
    assert has_element?(reloaded, "#support-widget-ticket-form")

    reloaded
    |> form("#support-widget-ticket-form",
      ticket: %{email: "", subject: "Need help", description: "Broken"}
    )
    |> render_submit()

    assert has_element?(reloaded, "#support-widget-error")

    # Providing email creates the linked ticket and shows the ticket pill
    reloaded
    |> form("#support-widget-ticket-form",
      ticket: %{email: "anon@example.com", subject: "Need help", description: "Broken"}
    )
    |> render_submit()

    assert has_element?(reloaded, "#support-widget-tickets")
    assert render(reloaded) =~ "SUP-"
  end

  test "widget streams bot chunks, shows unread dot when closed, and never renders internal notes" do
    admin_scope = Scope.for_user(superadmin_fixture())
    %{user: user} = scoped_member_fixture(:member)
    conn = log_in_user(build_conn(), user)

    {:ok, view, _} =
      live_isolated(conn, GoodBase.SupportWeb.WidgetLive, session: %{"start_path" => "/"})

    view |> element("#support-widget-launcher") |> render_click()

    view
    |> form("#support-widget-message-form", message: %{body: "Hi support"})
    |> render_submit()

    [session] = Support.list_customer_sessions(Scope.for_user(user))

    # Stream chunks appear live
    PubSub.broadcast_bot_stream(session.id, {:bot_stream_start, "s1"})
    PubSub.broadcast_bot_stream(session.id, {:bot_stream_chunk, "s1", "Streaming reply"})
    assert render(view) =~ "Streaming reply"

    PubSub.broadcast_bot_stream(session.id, {:bot_stream_end, "s1"})
    refute has_element?(view, "#support-widget-bot-stream")

    # Internal admin note never reaches the widget
    {:ok, _, _} =
      Support.send_admin_message(admin_scope, session.id, %{body: "SECRET INTERNAL NOTE"},
        visibility: :internal
      )

    refute render(view) =~ "SECRET INTERNAL NOTE"

    # Close widget, send public admin reply -> unread dot appears
    view |> element("#support-widget-close") |> render_click()
    refute has_element?(view, "#support-widget-unread")

    {:ok, _, _} =
      Support.send_admin_message(admin_scope, session.id, %{body: "Hello from human"},
        visibility: :public
      )

    assert has_element?(view, "#support-widget-unread")
  end

  test "user can start a new chat, switch between sessions, and open a specific session via widget topic" do
    admin_scope = Scope.for_user(superadmin_fixture())
    %{user: user, scope: scope} = scoped_member_fixture(:member)
    other_user = user_fixture()
    {:ok, other_session} = Support.start_new_session(Scope.for_user(other_user))

    conn = log_in_user(build_conn(), user)

    {:ok, view, _} =
      live_isolated(conn, WidgetLive, session: %{"start_path" => "/"})

    view |> element("#support-widget-launcher") |> render_click()

    view
    |> form("#support-widget-message-form", message: %{body: "First chat message"})
    |> render_submit()

    assert render(view) =~ "First chat message"
    [first_session] = Support.list_customer_sessions(scope)

    # Open session switcher and start a brand-new chat
    view |> element("#support-widget-sessions-toggle") |> render_click()
    assert has_element?(view, "#support-widget-sessions-drawer")
    assert has_element?(view, "#support-widget-session-#{first_session.id}")

    view |> element("#support-widget-new-chat") |> render_click()
    refute render(view) =~ "First chat message"

    view
    |> form("#support-widget-message-form", message: %{body: "Second chat message"})
    |> render_submit()

    assert render(view) =~ "Second chat message"

    [second_session, _] = Support.list_customer_sessions(scope)
    assert second_session.id != first_session.id

    # Switch back to the first session and confirm messages from the second do not bleed in
    view |> element("#support-widget-sessions-toggle") |> render_click()
    view |> element("#support-widget-session-#{first_session.id}") |> render_click()

    assert render(view) =~ "First chat message"
    refute render(view) =~ "Second chat message"

    {:ok, _, _} =
      Support.send_admin_message(admin_scope, second_session.id, %{body: "Only for second"},
        visibility: :public
      )

    refute render(view) =~ "Only for second"

    # Closing the active session shows the closed banner with a New chat button
    {:ok, _closed} = Support.close_session(admin_scope, first_session.id)
    assert has_element?(view, "#support-widget-closed-banner")
    assert has_element?(view, "#support-widget-closed-new-chat")

    # Closing the widget and broadcasting {:open_session, second_session.id} reopens the panel on second_session
    view |> element("#support-widget-close") |> render_click()
    refute has_element?(view, "#support-widget-panel")

    PubSub.broadcast_open_session(user.id, second_session.id)
    assert has_element?(view, "#support-widget-panel")
    assert render(view) =~ "Second chat message"
    assert render(view) =~ "Only for second"

    # Broadcasting another user's session ID is ignored
    PubSub.broadcast_open_session(user.id, other_session.id)
    assert render(view) =~ "Second chat message"
  end

  test "widget is hidden on /admin/* routes" do
    superadmin = superadmin_fixture()
    conn = build_conn() |> log_in_user(superadmin) |> get("/admin/support")
    refute html_response(conn, 200) =~ ~s|id="support-widget-launcher"|
  end
end
