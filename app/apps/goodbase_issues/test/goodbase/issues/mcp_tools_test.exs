defmodule GoodBase.Issues.MCPToolsTest do
  use GoodBaseWeb.MCPCase, async: false

  import GoodBase.MCPEnv, only: [put_admin_mcp_server: 1]

  alias GoodBase.Issues.{CloudForwarder, Error, Occurrence}
  alias GoodBase.Repo

  setup do
    put_admin_mcp_server(GoodBase.Issues.MCP.AdminServer)
    superadmin = superadmin_fixture()

    %{
      superadmin: superadmin,
      read_token: admin_access_token(superadmin, scope: "mcp:read"),
      rw_token: admin_access_token(superadmin, scope: "mcp:read mcp:write")
    }
  end

  test "tools/list exposes default admin tools alongside Issues tools", %{rw_token: token} do
    tool_names =
      build_conn()
      |> post_admin_mcp(token, request(1, "tools/list"))
      |> json_response(200)
      |> get_in(["result", "tools"])
      |> MapSet.new(& &1["name"])

    for name <- ~w(
          whoami
          query_account_profiles
          list_debug_log_entries
          get_workflows_overview
          list_settings
          list_feature_flags
          list_users
          list_errors
        ) do
      assert MapSet.member?(tool_names, name), "expected tool #{name} to be exposed"
    end
  end

  defp insert_error(attrs \\ %{}) do
    now = Map.get(attrs, :last_occurrence_at, DateTime.utc_now())

    defaults = %{
      fingerprint: :crypto.strong_rand_bytes(32) |> Base.encode16(case: :lower),
      source: "server",
      kind: "RuntimeError",
      reason: "** (RuntimeError) boom",
      source_function: "MyApp.Worker.run/1",
      source_line: "lib/my_app/worker.ex:42",
      status: "unresolved",
      muted: false,
      occurrence_count: 1,
      first_occurrence_at: now,
      last_occurrence_at: now
    }

    %Error{}
    |> Error.create_changeset(Map.merge(defaults, attrs))
    |> Repo.insert!()
  end

  defp insert_occurrence(error, attrs) do
    defaults = %{
      error_id: error.id,
      reason: error.reason,
      stacktrace: %{"lines" => ["lib/my_app/worker.ex:42: MyApp.Worker.run/1"]},
      context: %{"path" => "/checkout"},
      breadcrumbs: ["POST /checkout"],
      correlation_id: "req-123",
      trace_id: "trace-abc",
      inserted_at: DateTime.utc_now()
    }

    %Occurrence{error_id: error.id}
    |> Occurrence.create_changeset(Map.merge(defaults, attrs))
    |> Repo.insert!()
  end

  test "tools/list exposes all Issues admin tools with readOnly/idempotent hints", %{
    rw_token: token
  } do
    tools =
      build_conn()
      |> post_admin_mcp(token, request(1, "tools/list"))
      |> json_response(200)
      |> get_in(["result", "tools"])
      |> Map.new(&{&1["name"], &1})

    for name <- ~w(list_error_kinds list_errors get_error) do
      assert tools[name]["annotations"]["readOnlyHint"] == true, name
    end

    for name <- ~w(resolve_error reopen_error set_error_muted) do
      assert tools[name]["annotations"]["idempotentHint"] == true, name
    end
  end

  test "list_error_kinds and list_errors filter and paginate tied timestamps", %{
    read_token: token
  } do
    same_time = ~U[2026-12-10 12:00:00.000000Z]
    earlier = ~U[2026-12-10 11:00:00.000000Z]

    e1 =
      insert_error(%{
        source: "browser",
        kind: "TypeError",
        reason: "Cannot read properties of undefined",
        status: "resolved",
        muted: true,
        last_occurrence_at: earlier
      })

    e2 =
      insert_error(%{
        kind: "RuntimeError",
        reason: "payment timeout",
        last_occurrence_at: same_time
      })

    e3 =
      insert_error(%{
        kind: "ArgumentError",
        reason: "bad argument",
        last_occurrence_at: same_time
      })

    kinds = call_admin_tool(token, "list_error_kinds")["kinds"]
    assert Enum.all?(["ArgumentError", "RuntimeError", "TypeError"], &(&1 in kinds))

    page1 = call_admin_tool(token, "list_errors", %{"limit" => 2})
    assert length(page1["errors"]) == 2
    assert is_binary(page1["next_before"])

    page2 =
      call_admin_tool(token, "list_errors", %{"limit" => 2, "before" => page1["next_before"]})

    assert page2["next_before"] == nil
    all_ids = Enum.map(page1["errors"] ++ page2["errors"], & &1["id"])
    assert Enum.sort(all_ids) == Enum.sort([e1.id, e2.id, e3.id])
    assert List.last(all_ids) == e1.id

    filtered =
      call_admin_tool(token, "list_errors", %{
        "status" => "resolved",
        "source" => "browser",
        "kind" => "TypeError",
        "muted" => true,
        "search" => "undefined",
        "since" => "2026-12-10T10:30:00Z",
        "until" => "2026-12-10T11:30:00Z"
      })

    assert Enum.map(filtered["errors"], & &1["id"]) == [e1.id]
  end

  test "list_errors and get_error validate cursors, timestamps, and missing ids", %{
    read_token: token
  } do
    error = insert_error()
    t1 = ~U[2026-12-10 10:00:00.000000Z]
    t2 = ~U[2026-12-10 10:05:00.000000Z]

    o1 = insert_occurrence(error, %{correlation_id: "req-1", inserted_at: t1})
    o2 = insert_occurrence(error, %{correlation_id: "req-2", inserted_at: t2})

    detail1 =
      call_admin_tool(token, "get_error", %{"id" => error.id, "occurrences_limit" => 1})

    assert detail1["error"]["id"] == error.id

    assert [%{"id" => occ_id, "correlation_id" => "req-2", "trace_id" => "trace-abc"}] =
             detail1["occurrences"]

    assert occ_id == o2.id
    assert is_binary(detail1["next_occurrences_before"])

    detail2 =
      call_admin_tool(token, "get_error", %{
        "id" => error.id,
        "occurrences_limit" => 5,
        "occurrences_before" => detail1["next_occurrences_before"]
      })

    assert Enum.map(detail2["occurrences"], & &1["id"]) == [o1.id]
    assert detail2["next_occurrences_before"] == nil

    for {tool_name, args, fragment} <- [
          {"list_errors", %{"since" => "bad"}, "since"},
          {"list_errors", %{"until" => "bad"}, "until"},
          {"list_errors", %{"before" => "garbage"}, "before"},
          {"get_error", %{"id" => Ecto.UUID.generate()}, "not found"},
          {"get_error", %{"id" => "not-a-uuid"}, "not found"},
          {"get_error", %{"id" => error.id, "occurrences_before" => "garbage"},
           "occurrences_before"}
        ] do
      conn = post_admin_mcp(build_conn(), token, call(tool_name, 1, args))
      body = json_response(conn, 200)
      assert body["result"]["isError"] == true
      assert hd(body["result"]["content"])["text"] =~ fragment
    end
  end

  test "resolve_error, reopen_error, and set_error_muted require mcp:write and update state", %{
    read_token: read_token,
    rw_token: rw_token
  } do
    error = insert_error()
    on_exit(fn -> CloudForwarder.set_muted(error.fingerprint, false) end)

    conn = post_admin_mcp(build_conn(), read_token, call("resolve_error", 1, %{"id" => error.id}))
    assert json_response(conn, 403)["error"] == "insufficient_scope"
    assert hd(get_resp_header(conn, "www-authenticate")) =~ ~s(scope="mcp:write")

    resolved = call_admin_tool(rw_token, "resolve_error", %{"id" => error.id})
    assert resolved["error"]["status"] == "resolved"

    reopened = call_admin_tool(rw_token, "reopen_error", %{"id" => error.id})
    assert reopened["error"]["status"] == "unresolved"

    muted = call_admin_tool(rw_token, "set_error_muted", %{"id" => error.id, "muted" => true})
    assert muted["error"]["muted"] == true
    assert CloudForwarder.muted?(error.fingerprint)

    unmuted = call_admin_tool(rw_token, "set_error_muted", %{"id" => error.id, "muted" => false})
    assert unmuted["error"]["muted"] == false
    refute CloudForwarder.muted?(error.fingerprint)

    missing =
      post_admin_mcp(
        build_conn(),
        rw_token,
        call("resolve_error", 1, %{"id" => Ecto.UUID.generate()})
      )

    body = json_response(missing, 200)
    assert body["result"]["isError"] == true
    assert hd(body["result"]["content"])["text"] =~ "not found"
  end
end
