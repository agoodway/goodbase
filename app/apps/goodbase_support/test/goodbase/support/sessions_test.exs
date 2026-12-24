defmodule GoodBase.Support.SessionsTest do
  use GoodBase.Support.DataCase, async: true

  import GoodBase.AccountsFixtures
  import GoodBase.SupportFixtures

  alias GoodBase.Accounts.Scope
  alias GoodBase.Support
  alias GoodBase.Support.{PubSub, VisitorToken}

  describe "anonymous sessions" do
    test "creates a session, sends idempotent messages, captures email, and isolates other visitors" do
      caller = %{visitor_token: VisitorToken.generate(), ip: "198.51.100.1"}
      other_caller = %{visitor_token: VisitorToken.generate(), ip: "198.51.100.2"}

      {:ok, session} = Support.get_or_create_session(caller, start_path: "/pricing")
      assert session.visitor_context["start_path"] == "/pricing"
      assert session.status == :open

      {:ok, same_session} = Support.get_or_create_session(caller)
      assert same_session.id == session.id

      assert {:error, :not_found} == Support.get_customer_session(other_caller, session.id)

      {:ok, msg1, updated} =
        Support.send_customer_message(caller, session.id, %{
          body: "Need help with billing",
          external_id: "client-1"
        })

      assert updated.status == :waiting_on_support
      assert msg1.sender_type == :customer

      # Same external_id returns existing message idempotently
      {:ok, msg1_dup, _} =
        Support.send_customer_message(caller, session.id, %{
          body: "Need help with billing",
          external_id: "client-1"
        })

      assert msg1_dup.id == msg1.id

      {:ok, with_email} =
        Support.capture_visitor_email(caller, session.id, %{
          email: "visitor@example.com",
          name: "Pat"
        })

      assert with_email.visitor_email == "visitor@example.com"
      assert with_email.visitor_name == "Pat"
    end
  end

  describe "authenticated sessions and impersonation" do
    test "refuses impersonating scopes for session creation and messaging" do
      %{scope: scope, user: target} = scoped_member_fixture(:member)
      impersonator = superadmin_fixture()

      imp_scope =
        Scope.impersonate(scope, target, %{
          kind: :installation,
          user: impersonator,
          account_user: nil,
          impersonation_id: Ecto.UUID.generate(),
          expires_at: DateTime.add(DateTime.utc_now(), 600, :second)
        })

      assert {:error, :impersonating} == Support.get_or_create_session(imp_scope)

      {:ok, real_session} = Support.get_or_create_session(scope)

      assert {:error, :impersonating} ==
               Support.send_customer_message(imp_scope, real_session.id, %{body: "Spoof"})
    end
  end

  describe "admin session operations and internal note isolation" do
    test "public admin reply flips bot mode to human; internal notes never reach customer topic or list" do
      admin_scope = Scope.for_user(superadmin_fixture())
      regular_scope = Scope.for_user(user_fixture())
      session = session_fixture(%{responder_mode: :bot, status: :waiting_on_support})

      assert {:error, :unauthorized} == Support.list_admin_sessions(regular_scope)
      assert {:error, :unauthorized} == Support.take_over_session(regular_scope, session.id)

      PubSub.subscribe(PubSub.session_topic(session.id))
      PubSub.subscribe(PubSub.admin_session_topic(session.id))

      {:ok, note, session_after_note} =
        Support.send_admin_message(admin_scope, session.id, %{body: "VIP customer"},
          visibility: :internal
        )

      assert note.visibility == :internal
      assert session_after_note.responder_mode == :bot
      assert Support.list_public_messages(session.id) == []
      {:ok, admin_msgs} = Support.list_admin_messages(admin_scope, session.id)
      assert Enum.map(admin_msgs, & &1.id) == [note.id]

      # Only admin topic received the internal note (exactly 1 message in mailbox)
      assert_receive {:message_created, %{id: note_id, visibility: :internal}}
      assert note_id == note.id
      refute_receive {:message_created, _}

      {:ok, reply, session_after_reply} =
        Support.send_admin_message(admin_scope, session.id, %{body: "Hi, I can help!"},
          visibility: :public
        )

      assert reply.visibility == :public
      assert session_after_reply.responder_mode == :human
      assert session_after_reply.status == :waiting_on_customer
      assert session_after_reply.assigned_admin_id == admin_scope.user.id
      assert Enum.map(Support.list_public_messages(session.id), & &1.id) == [reply.id]

      {:ok, closed} = Support.close_session(admin_scope, session.id)
      assert closed.status == :closed
      assert closed.closed_at != nil

      {:ok, reopened} = Support.reopen_session(admin_scope, session.id)
      assert reopened.status == :open
      assert reopened.closed_at == nil
    end
  end

  describe "reported context capture" do
    test "captures sanitized start/latest pages, server-side role, browser/OS, and diagnostic ID without raw IP, cookies, or raw UA" do
      %{account: account, scope: scope} = scoped_member_fixture(:admin)

      ua =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 Chrome/131.0.0.0 Safari/537.36"

      {:ok, session} =
        Support.get_or_create_session(scope,
          start_path: "/dashboard/accounts/#{account.slug}/users?secret=drop",
          start_page_title: "Users · #{GoodBaseWeb.Brand.name()}",
          user_agent: ua,
          diagnostic_id: "req-start-1",
          cookies: %{"_ga_good" => "secret-cookie"}
        )

      assert session.visitor_context["start_path"] == "/dashboard/accounts/:account_slug/users"
      assert session.visitor_context["start_page_label"] == "Users"
      assert session.visitor_context["account_roles"] == ["Admin"]
      assert session.visitor_context["browser"] == "Chrome"
      assert session.visitor_context["os"] == "macOS"
      assert session.visitor_context["diagnostic_id"] == "req-start-1"
      refute Map.has_key?(session.visitor_context, "user_agent")
      refute Map.has_key?(session.visitor_context, "client_ip")
      refute Map.has_key?(session.visitor_context, "cookies")

      {:ok, msg, updated} =
        Support.send_customer_message(scope, session.id, %{
          body: "Now stuck on billing",
          page_path: "/dashboard/accounts/#{account.slug}/billing?plan=pro#cards",
          page_title: "Billing settings · #{GoodBaseWeb.Brand.name()}",
          diagnostic_id: "req-msg-2"
        })

      assert updated.visitor_context["start_path"] == "/dashboard/accounts/:account_slug/users"
      assert updated.visitor_context["latest_path"] == "/dashboard/accounts/:account_slug/billing"
      assert updated.visitor_context["latest_page_label"] == "Billing settings"
      assert updated.visitor_context["diagnostic_id"] == "req-msg-2"
      assert msg.metadata["page_path"] == "/dashboard/accounts/:account_slug/billing"
      assert msg.metadata["page_label"] == "Billing settings"
    end
  end
end
