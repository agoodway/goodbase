defmodule GoodBaseWeb.AccountProfiles.ParityTest do
  use GoodBaseWeb.ConnCase, async: false
  import Ecto.Query
  import Phoenix.LiveViewTest
  import GoodBase.AccountsFixtures, only: [admin_api_key_fixture: 2]

  alias GoodBase.AccountProfiles.{Assignment, Command, History, Input, Profile, Query, Reconciler}

  alias GoodBase.{
    AccountProfiles,
    AccountProfilesFixtures,
    Audit,
    MCP,
    MCPEnv,
    Oauth,
    Repo,
    TestEnv
  }

  alias GoodBaseWeb.MCPCase

  @moduletag :mcp
  @moduletag :oauth
  @api "/api/v1/admin/account-profiles/"
  @ui "/admin/account-profiles"
  @op "mcp.operation.pay_invoice"

  setup do
    MCPEnv.put_mcp_servers(server: MCP.DefaultServer, admin_server: MCP.DefaultAdminServer)
    :ok = Oauth.Provisioning.provision()
    ctx = AccountProfilesFixtures.install!()

    TestEnv.put_env_on_exit(:goodbase, Audit,
      api_key: "sk_test",
      base_url: "https://goodaudit.test",
      req_options: [plug: fn conn -> Plug.Conn.send_resp(conn, 500, "") end]
    )

    ctx
  end

  for adapter <- [:api, :mcp, :ui] do
    @tag timeout: 180_000
    test "the complete change matrix persists identical policy and audit counts via #{adapter}",
         ctx do
      client = client(unquote(adapter), ctx)
      reject_invalid(client, ctx.account.id)
      assert audited() == []
      lifecycle(client, ctx)
      assignments(client, ctx)
      exposure(client, ctx)
      exceptions(client, ctx)
      change(client, "update_alert_policy", value: %{"thresholds" => [75]})
      assert value(ctx.account.id, "alerts") == %{"thresholds" => [75]}
      inspect_reads(client, ctx)
      written = Repo.all(History.entries()) |> Enum.map(& &1.payload["action"])
      assert Enum.sort(written) == Enum.sort(Command.actions())
      assert Enum.sort(audited()) == Enum.sort(written)
    end
  end

  defp reject_invalid(client, id) do
    params = %{"action" => "set_permanent", "account_id" => id, "key" => "exports", "value" => 10}

    case client do
      {:api, conn} ->
        assert %{"errors" => %{"code" => "reason_required"}} =
                 json_response(post(conn, @api <> "preview", params), 422)

      {:mcp, token} ->
        call = MCPCase.call("preview_account_profile_change", 1, %{"command" => params})

        assert %{
                 "result" => %{
                   "isError" => true,
                   "structuredContent" => %{"error" => "reason_required"}
                 }
               } =
                 json_response(MCPCase.post_admin_mcp(build_conn(), token, call), 200)

      {:ui, view} ->
        view
        |> element("#profile-command")
        |> render_submit(%{"command" => Map.put(params, "value", "10")})

        refute has_element?(view, "#profile-apply")
        assert render(view) =~ "Enter a reason"
        render_patch(view, @ui)
    end
  end

  defp client(:api, ctx) do
    {_key, token} = admin_api_key_fixture(ctx.operator.user, scopes: ["api:read", "api:write"])
    {:api, put_req_header(build_conn(), "authorization", "Bearer " <> token)}
  end

  defp client(:mcp, ctx), do: {:mcp, MCPCase.admin_access_token(ctx.operator.user)}

  defp client(:ui, ctx) do
    conn = log_in_user(ctx.conn, ctx.operator.user)
    {:ok, view, _} = live(conn, @ui)
    {:ui, view}
  end

  defp change(client, action, attrs) do
    command = Map.new(attrs, fn {k, v} -> {to_string(k), v} end) |> Map.put("action", action)
    before = length(audited())
    submit(client, command)
    assert length(audited()) == before + 1, "missing audit for #{action}"
    assert action in audited()
  end

  defp submit({:api, conn}, command) do
    %{"token" => token} = json_response(post(conn, @api <> "preview", command), 200)
    assert json_response(post(conn, @api <> "apply", Map.put(command, "token", token)), 200)
  end

  defp submit({:mcp, token}, command) do
    %{"token" => revision} =
      MCPCase.call_admin_tool(token, "preview_account_profile_change", %{"command" => command})

    assert MCPCase.call_admin_tool(token, "apply_account_profile_change", %{
             "command" => command,
             "token" => revision
           })
  end

  defp submit({:ui, view}, command) do
    params = Map.new(command, fn {k, v} -> {k, form_value(v)} end)
    view |> element("#profile-command") |> render_submit(%{"command" => params})

    assert has_element?(view, "#profile-apply"), "preview failed for #{command["action"]}"

    view |> element("#profile-apply") |> render_click()
    refute has_element?(view, "#profile-preview")
  end

  defp form_value(v) when is_list(v), do: Enum.join(v, ",")
  defp form_value(v) when is_map(v), do: Jason.encode!(v)
  defp form_value(v), do: to_string(v)

  defp lifecycle(client, ctx) do
    change(client, "create", key: "spare", label: "Spare")
    spare = Repo.get_by!(Profile, key: "spare")
    change(client, "edit", profile_id: spare.id, label: "Edited", values: %{"exports" => 10})
    assert Repo.reload!(spare).values == %{"exports" => 10}
    change(client, "duplicate", profile_id: spare.id, key: "copy", label: "Copy")
    assert Repo.get_by!(Profile, key: "copy").values == %{"exports" => 10}
    change(client, "reset", profile_id: spare.id)
    assert Repo.reload!(spare).values == %{}
    change(client, "archive", profile_id: spare.id)
    assert Repo.reload!(spare).state == "archived"
    change(client, "restore", profile_id: spare.id)
    assert Repo.reload!(spare).state == "active"
    change(client, "delete", profile_id: spare.id)
    refute Repo.reload(spare)
    partner = Repo.get_by!(Profile, key: "partner")
    config = AccountProfilesFixtures.config()
    assert {:ok, _} = Reconciler.apply(1, Keyword.put(config, :profiles, [hd(config[:profiles])]))
    assert Repo.reload!(partner).state == "orphaned"
    change(client, "recover", profile_id: partner.id)
    assert Repo.reload!(partner).ownership == "custom"
    assert ctx.custom.state == "active"
  end

  defp assignments(client, ctx) do
    ids = [ctx.account.id, ctx.other.id]
    change(client, "assign", account_id: ctx.account.id, profile_id: ctx.custom.id)
    assert Repo.get!(Assignment, ctx.account.id).profile_id == ctx.custom.id
    change(client, "bulk_assign", account_ids: ids, profile_id: ctx.custom.id)
    assert Enum.all?(ids, &(Repo.get!(Assignment, &1).profile_id == ctx.custom.id))
    change(client, "clear_assignment", account_id: ctx.other.id)
    refute Repo.get(Assignment, ctx.other.id)
  end

  defp exposure(client, ctx) do
    change(client, "mark_reviewed", key: @op)
    assert Repo.exists?(from(r in "account_profile_reviews", where: r.key == @op))
    change(client, "set_global", key: "api", value: "deny")
    refute AccountProfiles.exposed?(ctx.member, :api, "pay_invoice")
    assert AccountProfiles.exposed?(ctx.member, :mcp, "pay_invoice")
    change(client, "reset_global", key: "api")
    assert AccountProfiles.exposed?(ctx.member, :api, "pay_invoice")

    change(client, "set_group",
      key: "mcp.group.invoices",
      value: "read_only",
      profile_id: ctx.custom.id
    )

    assert AccountProfiles.exposed?(ctx.member, :mcp, "show_invoice")
    refute AccountProfiles.exposed?(ctx.member, :mcp, "pay_invoice")
    assert value(ctx.other.id, @op) == "allow"
    change(client, "set_operation", key: @op, profile_id: ctx.custom.id, value: "allow")
    assert AccountProfiles.exposed?(ctx.member, :mcp, "pay_invoice")
    change(client, "reset_policy", key: @op, profile_id: ctx.custom.id)
    refute AccountProfiles.exposed?(ctx.member, :mcp, "pay_invoice")
  end

  defp exceptions(client, ctx) do
    id = ctx.account.id
    attrs = [account_id: id, key: "exports", reason: "Private", internal: true]
    expiry = DateTime.utc_now() |> DateTime.add(3600) |> DateTime.to_iso8601()
    change(client, "set_permanent", [value: 150_000] ++ attrs)
    assert value(id, "exports") == 150_000
    change(client, "set_temporary", [value: 250_000, expires_at: expiry] ++ attrs)
    assert value(id, "exports") == 250_000
    change(client, "replace_temporary", [value: 200_000, expires_at: expiry] ++ attrs)
    assert value(id, "exports") == 200_000
    change(client, "cancel_temporary", attrs)
    assert value(id, "exports") == 150_000
    change(client, "reset_override", attrs)
    assert value(id, "exports") == 100_000
  end

  defp value(id, key) do
    assert {:ok, decision} = AccountProfiles.resolve(id, key, DateTime.utc_now())
    decision.value
  end

  defp audited do
    Repo.all(
      from(r in "runs", prefix: "pgflow", where: r.flow_slug == "audit_deliver", select: r.input)
    )
    |> Enum.map(& &1["entry"]["action"])
    |> Enum.filter(&String.starts_with?(&1, "account_profile."))
    |> Enum.map(&String.replace_prefix(&1, "account_profile.", ""))
  end

  defp inspect_reads({:ui, view}, ctx) do
    for action <- Query.actions() -- Query.account_actions(), action != "inspect" do
      view |> element("[phx-value-name='#{action}']") |> render_click()

      assert has_element?(
               view,
               if(action == "list_operations", do: "#operations", else: "#profile-results")
             )
    end

    render_patch(view, @ui <> "?profile_id=" <> ctx.custom.id)
    assert render(view) =~ ctx.custom.label
    render_patch(view, @ui <> "?account_id=" <> ctx.account.id)

    for action <- Query.account_actions() do
      view |> element("[phx-value-name='#{action}']") |> render_click()

      if action in ["read_usage_history", "list_visible_expirations"] do
        assert has_element?(view, ".list-table", "No matching records.")
      else
        assert has_element?(view, "#profile-results", "exports")
      end
    end
  end

  defp inspect_reads(client, ctx) do
    for action <- Query.actions() do
      params = %{"action" => action, "account_id" => ctx.account.id}
      {:ok, query} = Input.query(params)
      {:ok, expected} = AccountProfiles.query(ctx.operator, query)
      assert read(client, params) == MCP.Result.jsonable(expected)
    end
  end

  defp read({:api, conn}, params), do: json_response(post(conn, @api <> "query", params), 200)

  defp read({:mcp, token}, params),
    do: MCPCase.call_admin_tool(token, "query_account_profiles", %{"query" => params})
end
