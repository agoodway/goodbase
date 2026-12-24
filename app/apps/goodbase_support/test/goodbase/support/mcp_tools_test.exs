defmodule GoodBase.Support.MCPToolsTest do
  use GoodBaseWeb.MCPCase, async: false

  import GoodBase.MCPEnv, only: [put_admin_mcp_server: 1]
  import GoodBase.SupportFixtures

  alias GoodBase.Support.MCP.AdminServer
  alias GoodBase.Support.{Sessions, Tickets}

  setup do
    put_admin_mcp_server(AdminServer)
    superadmin = superadmin_fixture()

    %{
      superadmin: superadmin,
      read_token: admin_access_token(superadmin, scope: "mcp:read"),
      rw_token: admin_access_token(superadmin, scope: "mcp:read mcp:write")
    }
  end

  test "tools/list exposes default admin tools, including account profiles", %{rw_token: token} do
    tools =
      build_conn()
      |> post_admin_mcp(token, request(1, "tools/list"))
      |> json_response(200)
      |> get_in(["result", "tools"])
      |> Map.new(&{&1["name"], &1})

    assert Map.has_key?(tools, "query_account_profiles")
    assert Map.has_key?(tools, "preview_account_profile_change")
    assert Map.has_key?(tools, "apply_account_profile_change")
  end

  test "tools/list exposes Support admin tools with readOnly/idempotent hints", %{
    rw_token: token
  } do
    tools =
      build_conn()
      |> post_admin_mcp(token, request(1, "tools/list"))
      |> json_response(200)
      |> get_in(["result", "tools"])
      |> Map.new(&{&1["name"], &1})

    for name <-
          ~w(get_support_stats list_support_tickets get_support_ticket list_support_sessions get_support_session) do
      assert tools[name]["annotations"]["readOnlyHint"] == true, name
    end

    for name <- ~w(update_support_ticket transition_support_session) do
      assert tools[name]["annotations"]["idempotentHint"] == true, name
    end
  end

  test "read tools query stats, tickets, and sessions safely without leaking visitor_token_hash",
       %{
         read_token: token
       } do
    account = account_fixture(%{name: "Support Co", slug: "support-co"})

    open_urgent =
      ticket_fixture(%{
        subject: "Billing outage",
        description: "Secret full description",
        status: :open,
        priority: :urgent,
        account_id: account.id,
        requester_email: "vip@example.com"
      })

    _resolved =
      ticket_fixture(%{
        subject: "Old issue",
        status: :resolved,
        priority: :low,
        requester_email: "old@example.com"
      })

    session =
      session_fixture(%{
        account_id: account.id,
        status: :waiting_on_support,
        responder_mode: :human,
        visitor_email: "chat@example.com",
        visitor_name: "Chat Visitor"
      })

    _msg = message_fixture(session, %{body: "Need help with billing"})

    stats = call_admin_tool(token, "get_support_stats")
    assert stats["open_tickets"] == 1
    assert stats["urgent_tickets"] == 1
    assert stats["human_chats_waiting"] == 1

    listed_tickets =
      call_admin_tool(token, "list_support_tickets", %{
        "status" => "open",
        "priority" => "urgent",
        "account_id" => account.id,
        "search" => "SUP-#{open_urgent.number}"
      })

    assert [ticket_row] = listed_tickets["tickets"]
    assert ticket_row["id"] == open_urgent.id
    assert ticket_row["account_slug"] == "support-co"
    refute Map.has_key?(ticket_row, "description")

    ticket_detail = call_admin_tool(token, "get_support_ticket", %{"id" => open_urgent.id})
    assert ticket_detail["ticket"]["description"] == "Secret full description"
    assert ticket_detail["entries"] == []

    listed_sessions =
      call_admin_tool(token, "list_support_sessions", %{
        "status" => "waiting_on_support",
        "responder_mode" => "human",
        "search" => "chat\0@example.com"
      })

    assert [session_row] = listed_sessions["sessions"]
    assert session_row["id"] == session.id
    refute Map.has_key?(session_row, "visitor_token_hash")

    session_detail = call_admin_tool(token, "get_support_session", %{"id" => session.id})
    assert session_detail["session"]["id"] == session.id
    refute Map.has_key?(session_detail["session"], "visitor_token_hash")
    assert [%{"body" => "Need help with billing"}] = session_detail["messages"]

    for {tool_name, args, fragment} <- [
          {"get_support_ticket", %{"id" => "not-a-uuid"}, "not found"},
          {"get_support_ticket", %{"id" => Ecto.UUID.generate()}, "not found"},
          {"get_support_session", %{"id" => "not-a-uuid"}, "not found"},
          {"list_support_tickets", %{"account_id" => "bad"}, "account_id"},
          {"list_support_sessions", %{"assigned_admin_id" => "bad"}, "assigned_admin_id"}
        ] do
      conn = post_admin_mcp(build_conn(), token, call(tool_name, 1, args))
      body = json_response(conn, 200)
      assert body["result"]["isError"] == true
      assert hd(body["result"]["content"])["text"] =~ fragment
    end
  end

  test "write tools enforce mcp:write, default replies to internal, and manage tickets and sessions",
       %{
         superadmin: superadmin,
         read_token: read_token,
         rw_token: rw_token
       } do
    session =
      session_fixture(%{
        status: :open,
        responder_mode: :bot,
        visitor_email: "customer@example.com",
        visitor_name: "Customer"
      })

    denied =
      post_admin_mcp(
        build_conn(),
        read_token,
        call("create_support_ticket", 1, %{
          "subject" => "Nope",
          "description" => "Denied",
          "requester_email" => "a@example.com"
        })
      )

    assert json_response(denied, 403)["error"] == "insufficient_scope"
    assert hd(get_resp_header(denied, "www-authenticate")) =~ ~s(scope="mcp:write")

    created =
      call_admin_tool(rw_token, "create_support_ticket", %{
        "subject" => "Escalated chat",
        "description" => "Escalated from live chat",
        "priority" => "high",
        "session_id" => session.id
      })

    ticket_id = created["ticket"]["id"]
    assert created["ticket"]["source"] == "chat_admin"
    assert created["ticket"]["session_id"] == session.id

    empty_update =
      post_admin_mcp(
        build_conn(),
        rw_token,
        call("update_support_ticket", 1, %{"id" => ticket_id})
      )

    assert json_response(empty_update, 200)["result"]["isError"] == true

    updated =
      call_admin_tool(rw_token, "update_support_ticket", %{
        "id" => ticket_id,
        "status" => "in_progress",
        "priority" => "urgent",
        "assigned_admin_id" => superadmin.id
      })

    assert updated["ticket"]["status"] == "in_progress"
    assert updated["ticket"]["priority"] == "urgent"
    assert updated["ticket"]["assigned_admin_id"] == superadmin.id
    assert length(updated["added_entries"]) == 3

    internal_note =
      call_admin_tool(rw_token, "reply_to_support_ticket", %{
        "id" => ticket_id,
        "body" => "Internal triage note"
      })

    assert internal_note["entry"]["visibility"] == "internal"

    public_reply =
      call_admin_tool(rw_token, "reply_to_support_ticket", %{
        "id" => ticket_id,
        "body" => "We are looking into this now.",
        "visibility" => "public"
      })

    assert public_reply["entry"]["visibility"] == "public"
    public_bodies = Enum.map(Tickets.list_public_ticket_entries(ticket_id), & &1.body)
    assert "We are looking into this now." in public_bodies
    refute "Internal triage note" in public_bodies

    sess_note =
      call_admin_tool(rw_token, "send_support_session_message", %{
        "id" => session.id,
        "body" => "Checking logs before replying"
      })

    assert sess_note["message"]["visibility"] == "internal"
    assert sess_note["session"]["responder_mode"] == "bot"

    sess_reply =
      call_admin_tool(rw_token, "send_support_session_message", %{
        "id" => session.id,
        "body" => "Hi there, jumping in to help.",
        "visibility" => "public"
      })

    assert sess_reply["message"]["visibility"] == "public"
    assert sess_reply["session"]["responder_mode"] == "human"
    assert sess_reply["session"]["status"] == "waiting_on_customer"
    public_msgs = Enum.map(Sessions.list_public_messages(session.id), & &1.body)
    assert "Hi there, jumping in to help." in public_msgs
    refute "Checking logs before replying" in public_msgs

    handed =
      call_admin_tool(rw_token, "transition_support_session", %{
        "id" => session.id,
        "action" => "hand_back_to_bot"
      })

    assert handed["session"]["responder_mode"] == "bot"

    taken =
      call_admin_tool(rw_token, "transition_support_session", %{
        "id" => session.id,
        "action" => "take_over"
      })

    assert taken["session"]["responder_mode"] == "human"
    assert taken["session"]["assigned_admin_id"] == superadmin.id

    closed =
      call_admin_tool(rw_token, "transition_support_session", %{
        "id" => session.id,
        "action" => "close"
      })

    assert closed["session"]["status"] == "closed"

    reopened =
      call_admin_tool(rw_token, "transition_support_session", %{
        "id" => session.id,
        "action" => "reopen"
      })

    assert reopened["session"]["status"] == "open"
  end

  test "standalone ticket creation and write-tool validation/FK/not_found errors return tool errors",
       %{rw_token: rw_token} do
    non_admin = user_fixture()
    account = account_fixture(%{name: "Solo Co", slug: "solo-co"})

    standalone =
      call_admin_tool(rw_token, "create_support_ticket", %{
        "subject" => "Standalone issue",
        "description" => "Opened directly by admin",
        "requester_email" => "solo@example.com",
        "account_id" => account.id
      })

    ticket_id = standalone["ticket"]["id"]
    assert standalone["ticket"]["source"] == "admin"
    assert standalone["ticket"]["session_id"] == nil
    assert standalone["ticket"]["account_id"] == account.id

    anon_session =
      session_fixture(%{
        status: :open,
        responder_mode: :human,
        visitor_email: nil,
        visitor_name: "Anon Visitor"
      })

    for {tool_name, args, fragment} <- [
          {"create_support_ticket",
           %{
             "subject" => "Needs email",
             "description" => "No email on anon chat",
             "session_id" => anon_session.id
           }, "requester_email is required"},
          {"create_support_ticket",
           %{
             "subject" => "Missing account",
             "description" => "Bad FK",
             "requester_email" => "a@example.com",
             "account_id" => Ecto.UUID.generate()
           }, "Account not found"},
          {"create_support_ticket",
           %{
             "subject" => "Non-admin assignee",
             "description" => "Not superadmin",
             "requester_email" => "a@example.com",
             "assigned_admin_id" => non_admin.id
           }, "superadmin"},
          {"create_support_ticket",
           %{
             "subject" => "Missing assignee",
             "description" => "Missing UUID",
             "requester_email" => "a@example.com",
             "assigned_admin_id" => Ecto.UUID.generate()
           }, "Assigned admin user not found"},
          {"update_support_ticket", %{"id" => ticket_id, "assigned_admin_id" => non_admin.id},
           "superadmin"},
          {"update_support_ticket",
           %{"id" => ticket_id, "assigned_admin_id" => Ecto.UUID.generate()},
           "Assigned admin user not found"},
          {"update_support_ticket", %{"id" => Ecto.UUID.generate(), "status" => "closed"},
           "not found"},
          {"reply_to_support_ticket", %{"id" => ticket_id, "body" => "   "}, "can't be blank"},
          {"reply_to_support_ticket", %{"id" => Ecto.UUID.generate(), "body" => "hi"},
           "not found"},
          {"send_support_session_message", %{"id" => Ecto.UUID.generate(), "body" => "hi"},
           "not found"},
          {"transition_support_session", %{"id" => Ecto.UUID.generate(), "action" => "close"},
           "not found"}
        ] do
      conn = post_admin_mcp(build_conn(), rw_token, call(tool_name, 1, args))
      body = json_response(conn, 200)
      assert body["result"]["isError"] == true, "#{tool_name} with #{inspect(args)}"
      assert hd(body["result"]["content"])["text"] =~ fragment
    end
  end
end
