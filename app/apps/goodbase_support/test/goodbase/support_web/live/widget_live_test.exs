defmodule GoodBase.SupportWeb.WidgetLiveTest do
  use GoodBase.SupportWeb.ConnCase, async: false

  import GoodBase.AccountsFixtures
  import GoodBase.SupportFixtures
  import Phoenix.LiveViewTest

  alias GoodBase.Accounts.Scope
  alias GoodBase.Storage
  alias GoodBase.Support
  alias GoodBase.Support.{PubSub, ReportedContext, VisitorToken}
  alias GoodBase.Support.Storage.Attachments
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

  test "sticky widget tracks page navigation, captures send-time page context and screenshot, and freezes ticket context" do
    %{account: account, user: member, scope: member_scope} = scoped_member_fixture(:admin)
    conn = log_in_user(build_conn(), member)

    ua =
      "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 Chrome/131.0.0.0 Safari/537.36"

    {:ok, view, _html} =
      live_isolated(conn, WidgetLive,
        session: %{
          "start_path" => "/dashboard",
          "user_agent" => ua
        }
      )

    view |> element("#support-widget-launcher") |> render_click()

    # Simulate LiveView navigation into an account page via PageContext hook
    render_hook(view, "page_context", %{
      "path" => "/dashboard/accounts/#{account.slug}/users",
      "search" => "?secret=drop",
      "title" => "Users · #{GoodBaseWeb.Brand.name()}"
    })

    # Attach an explicit screenshot inside the inset composer and send a chat message
    assert has_element?(view, ~s|#support-widget-attach-toggle[aria-pressed="false"]|)
    assert has_element?(view, "#support-widget-send[disabled]")

    png = <<137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13>>

    upload =
      file_input(view, "#support-widget-message-form", :chat_attachments, [
        %{name: "chat-screen.png", content: png, type: "image/png"}
      ])

    rendered = render_upload(upload, "chat-screen.png")
    assert rendered =~ ~s(aria-label="Remove chat-screen.png")
    assert has_element?(view, ~s|#support-widget-attach-toggle[aria-pressed="true"]|)
    refute has_element?(view, "#support-widget-send[disabled]")

    view
    |> form("#support-widget-message-form",
      message: %{body: "Cannot invite teammate"}
    )
    |> render_submit()

    [session] = Support.list_customer_sessions(member_scope)
    assert session.account_id == account.id
    assert session.visitor_context["start_path"] == "/dashboard/accounts/:account_slug/users"
    assert session.visitor_context["latest_path"] == "/dashboard/accounts/:account_slug/users"
    assert session.visitor_context["account_roles"] == ["Admin"]
    assert session.visitor_context["browser"] == "Chrome"
    assert session.visitor_context["os"] == "macOS"
    assert is_binary(session.visitor_context["diagnostic_id"])
    assert [%{"filename" => "chat-screen.png"}] = session.visitor_context["attachments"]

    # Navigate to Billing and file a ticket from the widget with its own screenshot
    view |> element("#support-widget-new-ticket") |> render_click()

    ticket_upload =
      file_input(view, "#support-widget-ticket-form", :ticket_attachments, [
        %{name: "ticket-screen.png", content: png, type: "image/png"}
      ])

    assert render_upload(ticket_upload, "ticket-screen.png") =~ "ticket-screen.png"

    view
    |> form("#support-widget-ticket-form",
      ticket: %{
        subject: "Billing page error",
        description: "Upgrade button fails"
      }
    )
    |> render_submit(%{
      "ticket" => %{
        "page_path" => "/dashboard/accounts/#{account.slug}/billing?plan=pro",
        "page_title" => "Billing settings · #{GoodBaseWeb.Brand.name()}"
      }
    })

    [ticket] = Support.list_session_tickets(session.id)
    assert ticket.reported_context["submission_source"] == "widget"
    assert ticket.reported_context["page_path"] == "/dashboard/accounts/:account_slug/billing"
    assert ticket.reported_context["page_label"] == "Billing settings"
    assert ticket.reported_context["chat_start_path"] == "/dashboard/accounts/:account_slug/users"
    assert ticket.reported_context["account_roles"] == ["Admin"]
    assert [%{"filename" => "ticket-screen.png"}] = ticket.reported_context["attachments"]
  end

  test "anonymous visitor can attach screenshots and general files and receives admin attachments live while internal attachments stay hidden" do
    superadmin = superadmin_fixture()
    admin_scope = Scope.for_user(superadmin)

    conn = get(build_conn(), "/")
    visitor_token = get_session(conn, VisitorToken.session_key())

    widget_conn =
      conn
      |> recycle()
      |> init_test_session(%{VisitorToken.session_key() => visitor_token})

    {:ok, view, _html} =
      live_isolated(widget_conn, WidgetLive, session: %{"start_path" => "/"})

    view |> element("#support-widget-launcher") |> render_click()
    assert has_element?(view, "#support-widget-attach-toggle")

    png = <<137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13>>
    txt = "stack trace line 1\nstack trace line 2"

    upload =
      file_input(view, "#support-widget-message-form", :chat_attachments, [
        %{name: "anon-shot.png", content: png, type: "image/png"},
        %{name: "trace.txt", content: txt, type: "text/plain"}
      ])

    assert render_upload(upload, "anon-shot.png") =~ "anon-shot.png"
    assert render_upload(upload, "trace.txt") =~ "trace.txt"

    # Attachment-only send works without typed text
    view
    |> form("#support-widget-message-form", message: %{body: ""})
    |> render_submit()

    rendered = render(view)
    assert rendered =~ "Attached 2 files."
    assert rendered =~ "anon-shot.png"
    assert rendered =~ "trace.txt"

    # Signed download links actually serve the uploaded bytes with safe headers
    hrefs =
      rendered
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#support-widget-messages a[href^='/storage/files/']")
      |> LazyHTML.attribute("href")

    assert length(hrefs) == 2

    txt_href =
      Enum.find(hrefs, fn href ->
        resp = get(build_conn(), href)
        resp.status == 200 and resp.resp_body == txt
      end)

    assert is_binary(txt_href)
    txt_resp = get(build_conn(), txt_href)
    assert get_resp_header(txt_resp, "x-content-type-options") == ["nosniff"]

    # Admin sends a public reply with an attachment -> anonymous visitor sees it live and can download it
    [session] = Support.list_customer_sessions(%{visitor_token: visitor_token})

    {:ok, rep_pdf} =
      Storage.upload_file(admin_scope, Attachments, %{
        binary: "%PDF-1.4\nrep-instructions",
        filename: "fix-steps.pdf",
        content_type: "application/pdf"
      })

    {:ok, _reply_msg, _session} =
      Support.send_admin_message(
        admin_scope,
        session.id,
        %{
          body: "Follow the attached guide",
          attachments: [ReportedContext.format_attachment(rep_pdf)]
        },
        visibility: :public
      )

    after_admin = render(view)
    assert after_admin =~ "Follow the attached guide"
    assert after_admin =~ "fix-steps.pdf"

    rep_href =
      after_admin
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#support-widget-messages a[href^='/storage/files/']")
      |> Enum.find_value(fn el ->
        if LazyHTML.text(el) =~ "fix-steps.pdf", do: List.first(LazyHTML.attribute(el, "href"))
      end)

    assert is_binary(rep_href)
    rep_resp = get(build_conn(), rep_href)
    assert rep_resp.status == 200
    assert rep_resp.resp_body == "%PDF-1.4\nrep-instructions"

    # Admin internal note with attachment never reaches the widget
    {:ok, secret_file} =
      Storage.upload_file(admin_scope, Attachments, %{
        binary: "internal only",
        filename: "secret-runbook.txt",
        content_type: "text/plain"
      })

    {:ok, _internal_msg, _session} =
      Support.send_admin_message(
        admin_scope,
        session.id,
        %{body: "Internal note", attachments: [ReportedContext.format_attachment(secret_file)]},
        visibility: :internal
      )

    refute render(view) =~ "secret-runbook.txt"
  end

  test "signed-in user on public / without an account can attach general files and see admin replies" do
    user = user_fixture()
    conn = log_in_user(build_conn(), user)

    {:ok, view, _html} = live_isolated(conn, WidgetLive, session: %{"start_path" => "/"})
    view |> element("#support-widget-launcher") |> render_click()
    assert has_element?(view, "#support-widget-attach-toggle")

    upload =
      file_input(view, "#support-widget-message-form", :chat_attachments, [
        %{name: "report.csv", content: "a,b\n1,2\n", type: "text/csv"}
      ])

    assert render_upload(upload, "report.csv") =~ "report.csv"

    view
    |> form("#support-widget-message-form", message: %{body: "CSV attached"})
    |> render_submit()

    rendered = render(view)
    assert rendered =~ "CSV attached"
    assert rendered =~ "report.csv"
  end

  test "allow_anonymous_attachments: false hides attachments for anonymous visitors" do
    previous = Application.fetch_env(:goodbase_support, :allow_anonymous_attachments)

    on_exit(fn ->
      case previous do
        {:ok, val} -> Application.put_env(:goodbase_support, :allow_anonymous_attachments, val)
        :error -> Application.delete_env(:goodbase_support, :allow_anonymous_attachments)
      end
    end)

    Application.put_env(:goodbase_support, :allow_anonymous_attachments, false)

    conn = get(build_conn(), "/")
    visitor_token = get_session(conn, VisitorToken.session_key())

    widget_conn =
      conn
      |> recycle()
      |> init_test_session(%{VisitorToken.session_key() => visitor_token})

    {:ok, view, _html} =
      live_isolated(widget_conn, WidgetLive, session: %{"start_path" => "/"})

    view |> element("#support-widget-launcher") |> render_click()
    refute has_element?(view, "#support-widget-attach-toggle")
  end
end
