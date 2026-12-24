defmodule GoodBase.SupportWeb.Admin.ChatsLiveTest do
  use GoodBase.SupportWeb.ConnCase, async: false

  import GoodBase.AccountsFixtures
  import GoodBase.SupportFixtures
  import Phoenix.LiveViewTest

  alias GoodBase.Accounts.Scope
  alias GoodBase.Storage
  alias GoodBase.Support
  alias GoodBase.Support.ReportedContext
  alias GoodBase.Support.Storage.Screenshots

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
    admin_scope = Scope.for_user(superadmin)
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
    assert has_element?(show_view, "#admin-chat-hand-to-bot")
    assert {:ok, %{responder_mode: :human}} = Support.get_admin_session(admin_scope, session.id)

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
    assert has_element?(show_view, "#admin-chat-reopen")
    assert {:ok, %{status: :closed}} = Support.get_admin_session(admin_scope, session.id)
    show_view |> element("#admin-chat-reopen") |> render_click()
    assert has_element?(show_view, "#admin-chat-close")
    assert {:ok, %{status: :open}} = Support.get_admin_session(admin_scope, session.id)
  end

  test "admin chat detail renders Reported context panel, user/account links, diagnostic ID copy button, and screenshots" do
    superadmin = superadmin_fixture()
    %{account: account, user: member, scope: member_scope} = scoped_member_fixture(:owner)

    png_path =
      Path.join(System.tmp_dir!(), "chat-admin-test-#{System.unique_integer([:positive])}.png")

    File.write!(png_path, <<137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13>>)
    on_exit(fn -> File.rm(png_path) end)

    {:ok, stored} =
      Storage.upload_file(
        member_scope,
        Screenshots,
        %{path: png_path, filename: "chat-proof.png", content_type: "image/png"}
      )

    {:ok, session} =
      Support.get_or_create_session(member_scope,
        start_path: "/dashboard/accounts/#{account.slug}/users",
        start_page_title: "Users · #{GoodBaseWeb.Brand.name()}",
        user_agent:
          "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 Chrome/131.0.0.0 Safari/537.36",
        diagnostic_id: "diag-chat-77"
      )

    {:ok, _msg, _updated} =
      Support.send_customer_message(member_scope, session.id, %{
        body: "Billing page froze",
        page_path: "/dashboard/accounts/#{account.slug}/billing",
        page_title: "Billing settings · #{GoodBaseWeb.Brand.name()}",
        diagnostic_id: "diag-chat-88",
        attachments: [ReportedContext.format_attachment(stored)]
      })

    {:ok, view, html} =
      build_conn()
      |> log_in_user(superadmin)
      |> live("/admin/support/chats/#{session.id}")

    assert has_element?(view, "#admin-chat-reported-context")
    assert has_element?(view, "#admin-chat-user-link")
    assert has_element?(view, "#admin-chat-account-link")
    assert has_element?(view, "#admin-chat-reported-context-diagnostic-link")
    assert has_element?(view, "#admin-chat-reported-context-copy-diagnostic-id")
    assert has_element?(view, "#admin-chat-reported-context-screenshots")

    assert html =~ "Billing settings"
    assert html =~ "/dashboard/accounts/:account_slug/billing"
    assert html =~ "/dashboard/accounts/:account_slug/users"
    assert html =~ "Owner"
    assert html =~ "Chrome on macOS"
    assert html =~ "diag-chat-88"
    assert html =~ "chat-proof.png"
    assert html =~ member.email
  end

  test "admin can send image and general file attachments in public replies and internal notes without polluting reported context" do
    superadmin = superadmin_fixture()
    %{scope: member_scope} = scoped_member_fixture(:member)
    {:ok, session} = Support.get_or_create_session(member_scope)

    {:ok, view, _html} =
      build_conn()
      |> log_in_user(superadmin)
      |> live("/admin/support/chats/#{session.id}")

    assert has_element?(view, "#admin-chat-composer")
    assert has_element?(view, ~s|#admin-chat-attach-toggle[aria-pressed="false"]|)

    png = <<137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13>>
    pdf = "%PDF-1.4\nadmin-guide"

    upload =
      file_input(view, "#admin-chat-reply-form", :reply_attachments, [
        %{name: "walkthrough.png", content: png, type: "image/png"},
        %{name: "steps.pdf", content: pdf, type: "application/pdf"}
      ])

    staged = render_upload(upload, "walkthrough.png")
    assert staged =~ "walkthrough.png"
    staged = render_upload(upload, "steps.pdf")
    assert staged =~ "steps.pdf"

    # Attachment-only public reply works with empty body
    view
    |> form("#admin-chat-reply-form", reply: %{visibility: "public", body: ""})
    |> render_submit()

    rendered = render(view)
    assert rendered =~ "Attached 2 files."
    assert rendered =~ "walkthrough.png"
    assert rendered =~ "steps.pdf"
    refute has_element?(view, "#admin-chat-reported-context-screenshots")

    # Internal note with attachment stays internal and never gets an account_id readable by members
    internal_upload =
      file_input(view, "#admin-chat-reply-form", :reply_attachments, [
        %{name: "internal-audit.txt", content: "secret internal note", type: "text/plain"}
      ])

    render_upload(internal_upload, "internal-audit.txt")

    view
    |> form("#admin-chat-reply-form", reply: %{visibility: "internal", body: "Internal trace"})
    |> render_submit()

    assert render(view) =~ "internal-audit.txt"

    {:ok, messages} =
      Support.list_admin_messages(Scope.for_user(superadmin), session.id)

    internal_msg = Enum.find(messages, &(&1.visibility == :internal))
    assert [%{"file_id" => internal_file_id}] = internal_msg.metadata["attachments"]
    assert {:ok, stored_internal} = Storage.get_file_admin(internal_file_id)
    assert is_nil(stored_internal.account_id)
    assert {:error, :not_found} = Storage.get_file(member_scope, internal_file_id)
    assert {:error, :unauthorized} = Storage.url(member_scope, stored_internal)
  end
end
