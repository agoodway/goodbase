defmodule GoodBaseWeb.AccountProfiles.JourneyTest do
  use GoodBaseWeb.MCPCase, async: false

  alias GoodBase.{AccountProfiles, AccountProfilesFixtures, Repo, Usage}
  alias GoodBase.AccountProfiles.{Alerts.Job, Command, Query}
  alias GoodBase.Notifications.Notification

  setup do
    AccountProfilesFixtures.install!()
  end

  defp change(ctx, fields) do
    command =
      struct!(
        Command,
        Keyword.merge([account_id: ctx.account.id, reason: "Operator only"], fields)
      )

    assert {:ok, preview} = AccountProfiles.preview(ctx.operator, command)
    assert {:ok, _} = AccountProfiles.apply_change(ctx.operator, command, preview.token)
  end

  test "temporary growth ends at expiry, preserving counters and the permanent exception", ctx do
    now = DateTime.utc_now()
    expiry = DateTime.add(now, 3600)
    id = ctx.account.id

    assert {:ok, %{limit: 100_000}} = Usage.status(id, "exports", now)

    change(ctx,
      action: "update_alert_policy",
      value: %{"expiration" => true, "recipients" => ["admins"]}
    )

    change(ctx, action: "set_permanent", key: "exports", value: 150_000)
    change(ctx, action: "set_temporary", key: "exports", value: 250_000, expires_at: expiry)

    change(ctx,
      action: "set_temporary",
      key: "retention",
      value: 7,
      expires_at: expiry,
      internal: true
    )

    change(ctx,
      action: "set_temporary",
      key: "api.operation.pay_invoice",
      value: "deny",
      expires_at: expiry,
      internal: true
    )

    assert {:ok, %{limit: 250_000}} = Usage.status(id, "exports", now)
    assert {:ok, _} = Usage.consume(id, "exports", 160_000, "sale", now)

    assert {:ok, %{limit: 150_000, current: 160_000, remaining: 0}} =
             Usage.status(id, "exports", expiry)

    assert {:error, :limit_exceeded} = Usage.consume(id, "exports", 1, "over", expiry)
    assert {:ok, %{value: 90}} = AccountProfiles.resolve(id, "retention", expiry)

    assert {:ok, %{value: "allow"}} =
             AccountProfiles.resolve(id, "api.operation.pay_invoice", expiry)

    assert {:ok, %{value: 100_000}} = AccountProfiles.resolve(ctx.other.id, "exports", expiry)

    assert {:ok, %{items: [%{key: "exports"}]}} =
             AccountProfiles.query(ctx.member, %Query{action: "list_visible_expirations"})

    Job.run(expiry)
    Job.run(DateTime.add(expiry, 60))
    assert [notice] = Repo.all(Notification)
    assert notice.user_id == ctx.admin.user.id
    assert notice.params == %{"event" => "expired", "key" => "exports"}
  end

  test "a legacy MCP session and an existing service account key see independent changes", ctx do
    %{account: a, member: member} = ctx
    token = access_token(member.user, a)
    session = legacy_session(mcp_path(a), token)
    params = %{"name" => "whoami", "arguments" => %{}}

    assert %{"result" => _} =
             json_response(post_legacy_mcp(session, token, 1, "tools/call", params), 200)

    key = service_account_api_key_fixture(a, scopes: ["api:read"])
    conn = put_req_header(build_conn(), "authorization", "Bearer " <> key)
    change(ctx, action: "set_permanent", key: "mcp.operation.whoami", value: "deny")

    assert %{"error" => %{"code" => -32_003}} =
             json_response(post_legacy_mcp(session, token, 2, "tools/call", params), 200)

    assert {:ok, %{current: 1}} = Usage.status(a.id, "usage.mcp", DateTime.utc_now())
    response = get(conn, "/api/v1/account/profile")
    assert json_response(response, 200)
    assert get_resp_header(response, "cache-control") == ["private, no-store"]
    refute response.resp_body =~ "Operator only"
    change(ctx, action: "set_permanent", key: "api.operation.getAccountProfile", value: "deny")
    assert json_response(get(conn, "/api/v1/account/profile"), 403)
    change(ctx, action: "reset_override", key: "mcp.operation.whoami")

    assert %{"result" => _} =
             json_response(post_legacy_mcp(session, token, 3, "tools/call", params), 200)

    delete_legacy_session(session, token)
  end
end
