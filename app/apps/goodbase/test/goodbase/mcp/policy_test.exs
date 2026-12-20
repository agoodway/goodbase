defmodule GoodBase.MCP.PolicyTest do
  use ExUnit.Case, async: true

  @moduletag :mcp

  alias GoodBase.AccountProfiles.Query
  alias GoodBase.Accounts.{Scope, ServiceAccount, User}
  alias GoodBase.Authorization.Rule
  alias GoodBase.MCP.{Context, Policy}

  alias GoodBase.MCPFixtures.{
    AccountServerWithAdminTool,
    AdminServer,
    AdminServerWithAccountTool,
    BadPermissionServer,
    BrokenLinkServer,
    DanglingServer,
    InlineServer,
    NotAServer,
    PlainHtmlServer,
    PromptServer,
    ResourceServer,
    Server,
    TemplateServer,
    UnruledServer,
    UnruledViewServer
  }

  defmodule LegacyTools do
    use Arbor.MCP.Server.Handler
    use Arbor.MCP.Server.DSL

    alias GoodBase.MCP.Result, as: MCPResult

    def __mcp_access__, do: [{"legacy", :read, nil, false}]

    tool "legacy", "A component compiled before access options existed" do
      run(fn _args, state -> {:ok, MCPResult.ok(%{}), state} end)
    end
  end

  test "build/1 collects rules from Core and the server's components" do
    assert {:ok, rules} = Policy.build(Server)
    assert rules["whoami"] == %Rule{scope: "mcp:read", permission: nil, service_account: true}
    assert rules["list_notes"] == %Rule{scope: "mcp:read", permission: "members:view"}
    assert rules["add_note"] == %Rule{scope: "mcp:write", permission: "members:invite"}
    assert rules["ui://notes/board.html"] == %Rule{scope: "mcp:read", permission: "members:view"}
    assert map_size(rules) == 5
  end

  test "build/2 collects superadmin rules from an admin server and DefaultAdminServer" do
    assert {:ok, rules} = Policy.build(GoodBase.MCP.DefaultAdminServer, :admin)

    read_tools = ~w(
      whoami query_account_profiles
      list_debug_log_events list_debug_log_entries get_debug_log_entry
      get_workflows_overview list_workflow_workers list_workflow_runs get_workflow_run
      list_settings
      list_feature_flags get_feature_flag evaluate_feature_flag list_feature_flag_groups
      list_users get_user
    )

    write_tools = ~w(
      preview_account_profile_change apply_account_profile_change
      update_setting reset_setting
      create_feature_flag update_feature_flag set_feature_flag_enabled
      set_feature_flag_account_override add_feature_flag_account remove_feature_flag_account
      set_feature_flag_user_override remove_feature_flag_user_override
      set_feature_flag_group_override remove_feature_flag_group_override
      set_feature_flag_rollout
    )

    for tool <- read_tools do
      assert rules[tool] == %Rule{scope: "mcp:read", permission: nil, superadmin: true}, tool
    end

    for tool <- write_tools do
      assert rules[tool] == %Rule{scope: "mcp:write", permission: nil, superadmin: true}, tool
    end

    assert map_size(rules) == length(read_tools) + length(write_tools)
  end

  test "build/2 rejects servers and tools whose audience does not match" do
    assert {:error, msg} = Policy.build(AdminServer, :account)
    assert msg =~ "admin MCP server"

    assert {:error, msg} = Policy.build(Server, :admin)
    assert msg =~ "account MCP server"

    assert {:error, msg} = Policy.build(AccountServerWithAdminTool, :account)
    assert msg =~ "admin_ping" and msg =~ "superadmin: true"

    assert {:error, msg} = Policy.build(AdminServerWithAccountTool, :admin)
    assert msg =~ "list_notes" and msg =~ "superadmin: true"
  end

  test "the default server exposes identity and read-only account tools" do
    assert {:ok, %{"whoami" => _} = rules} = Policy.build(GoodBase.MCP.DefaultServer)

    assert Enum.sort(Map.keys(rules)) ==
             Enum.sort(["whoami" | Query.account_actions()])
  end

  for {server, fragment} <- [
        {UnruledServer, "loose"},
        {DanglingServer, "ghost"},
        {BadPermissionServer, "nope:nothing"},
        {InlineServer, "component"},
        {ResourceServer, "only ui:// MCP Apps views"},
        {PlainHtmlServer, "text/html;profile=mcp-app"},
        {UnruledViewServer,
         "ui://loose/view.html\" in GoodBase.MCPFixtures.UnruledViewTools has no access rule"},
        {BrokenLinkServer, "ui://missing/view.html"},
        {TemplateServer, "resource template \"fixture://notes/{id}\""},
        {PromptServer, "prompt \"summarize\""},
        {NotAServer, "GoodBase.MCP.Server"}
      ] do
    test "build/1 rejects #{inspect(server)}" do
      assert {:error, message} = Policy.build(unquote(server))
      assert message =~ unquote(fragment)
    end
  end

  test "build/1 rejects a module that does not exist" do
    assert {:error, message} = Policy.build(GoodBase.MCPFixtures.Missing)
    assert message =~ "GoodBase.MCP.Server"
  end

  describe "build/3 with extra components" do
    defmodule DuplicateNoteTools do
      use GoodBase.MCP.Tools

      alias GoodBase.MCP.Result, as: MCPResult

      access "list_notes", scope: :read, permission: "members:view"

      tool "list_notes", "Duplicate list_notes" do
        run(fn _args, state -> {:ok, MCPResult.ok(%{notes: []}), state} end)
      end
    end

    test "composes rules from server and extra components without duplicating compiled ones" do
      assert {:ok, rules} =
               Policy.build(GoodBase.MCP.DefaultServer, :account, [
                 GoodBase.MCPFixtures.NoteTools,
                 GoodBase.MCPFixtures.ViewTools
               ])

      assert Map.keys(rules) |> Enum.sort() == [
               "add_note",
               "list_notes",
               "list_visible_expirations",
               "read_effective_profile",
               "read_usage",
               "read_usage_history",
               "show_board",
               "ui://notes/board.html",
               "whoami"
             ]

      rules = Map.drop(rules, Query.account_actions())

      # Repeating a component already compiled into Server is a no-op.
      assert {:ok, ^rules} =
               Policy.build(GoodBase.MCPFixtures.Server, :account, [
                 GoodBase.MCPFixtures.NoteTools
               ])
    end

    test "rejects a server module or non-component passed as an extra component" do
      assert {:error, msg} =
               Policy.build(GoodBase.MCP.DefaultServer, :account, [GoodBase.MCPFixtures.Server])

      assert msg =~ "GoodBase.MCP.Tools"

      assert {:error, msg} = Policy.build(GoodBase.MCP.DefaultServer, :account, [NotAServer])
      assert msg =~ "GoodBase.MCP.Tools"
    end

    test "rejects duplicate tool names across components" do
      assert {:error, msg} =
               Policy.build(GoodBase.MCPFixtures.Server, :account, [DuplicateNoteTools])

      assert msg =~ "duplicate tool \"list_notes\""
    end
  end

  describe "service accounts" do
    defmodule ServiceTools do
      use GoodBase.MCP.Tools

      alias GoodBase.MCP.Result, as: MCPResult

      access "default_permission", scope: :read, permission: "members:view"
      access "people_only", scope: :read, permission: "members:view", service_account: false
      access "default_open", scope: :read, permission: nil
      access "accepted", scope: :read, permission: nil, service_account: true

      access "ui://fixture/open.html", scope: :read, permission: nil
      access "ui://fixture/accepted.html", scope: :read, permission: nil, service_account: true

      resource "ui://fixture/open.html", "Fixture" do
        mime_type("text/html;profile=mcp-app")
        read(fn %{uri: uri}, state -> {:ok, MCPResult.view(uri, "<p>x</p>"), state} end)
      end

      resource "ui://fixture/accepted.html", "Fixture" do
        mime_type("text/html;profile=mcp-app")
        read(fn %{uri: uri}, state -> {:ok, MCPResult.view(uri, "<p>x</p>"), state} end)
      end

      tool "default_permission", "Fixture" do
        run(fn _args, state -> {:ok, MCPResult.ok(%{}), state} end)
      end

      tool "people_only", "Fixture" do
        run(fn _args, state -> {:ok, MCPResult.ok(%{}), state} end)
      end

      tool "default_open", "Fixture" do
        run(fn _args, state -> {:ok, MCPResult.ok(%{}), state} end)
      end

      tool "accepted", "Fixture" do
        run(fn _args, state -> {:ok, MCPResult.ok(%{}), state} end)
      end
    end

    setup do
      {:ok, rules} = Policy.build(GoodBase.MCP.DefaultServer, :account, [ServiceTools])
      id = Ecto.UUID.generate()

      service = %Scope{
        service_account: %ServiceAccount{id: id},
        service_credential: %{kind: :api_key, id: id, oauth_client_id: nil, scopes: ["mcp:read"]},
        permissions: MapSet.new(["members:view"])
      }

      %{rules: rules, service: service}
    end

    test "both values of service_account: reach the rule", %{rules: rules} do
      assert rules["default_permission"].service_account == nil
      assert rules["people_only"].service_account == false
      assert rules["default_open"].service_account == nil
      assert rules["accepted"].service_account == true
    end

    test "only tools that accept them can be called or listed", %{rules: rules, service: service} do
      for name <- ["default_permission", "accepted" | Query.account_actions()] do
        assert Policy.authorize_permissions(rules, call(name, 1), service) == :ok, name
        assert Policy.callable?(rules, name, context(service)), name
      end

      # The permission is held, so naming it would send the caller the wrong way.
      for name <- ["people_only", "default_open"] do
        assert {:error, [%{id: 1, tool: ^name, permission: "service account access"}]} =
                 Policy.authorize_permissions(rules, call(name, 1), service)

        refute Policy.callable?(rules, name, context(service)), name
      end
    end

    test "a view without a permission refuses them unless it accepts them", ctx do
      read = &%{"id" => 1, "method" => "resources/read", "params" => %{"uri" => &1}}

      assert {:error, [%{permission: "service account access"}]} =
               Policy.authorize_permissions(
                 ctx.rules,
                 read.("ui://fixture/open.html"),
                 ctx.service
               )

      assert Policy.authorize_permissions(
               ctx.rules,
               read.("ui://fixture/accepted.html"),
               ctx.service
             ) == :ok

      refute Policy.callable?(ctx.rules, "ui://fixture/open.html", context(ctx.service))
      assert Policy.callable?(ctx.rules, "ui://fixture/accepted.html", context(ctx.service))
    end

    test "a missing permission is named", %{rules: rules, service: service} do
      assert {:error, [%{permission: "members:view"}]} =
               Policy.authorize_permissions(
                 rules,
                 call("default_permission", 1),
                 %{service | permissions: MapSet.new()}
               )
    end

    test "superadmin tools refuse them", %{service: service} do
      {:ok, rules} = Policy.build(AdminServer, :admin)

      assert {:error, [%{tool: "admin_ping"}]} =
               Policy.authorize_permissions(rules, call("admin_ping", 1), service)
    end

    test "a component without access options keeps the defaults" do
      refute function_exported?(LegacyTools, :__mcp_access_options__, 0)
      {:ok, rules} = Policy.build(GoodBase.MCP.DefaultServer, :account, [LegacyTools])
      assert rules["legacy"] == %Rule{scope: "mcp:read", permission: nil}
    end

    defp context(scope), do: %Context{scope: scope, oauth_scopes: ["mcp:read"]}
  end

  test "scopes/0 lists both MCP scopes" do
    assert Policy.scopes() == ["mcp:read", "mcp:write"]
  end

  describe "granted/1" do
    test "keeps only MCP scopes, once each" do
      assert Policy.granted("mcp:read openid mcp:write mcp:read") == ["mcp:read", "mcp:write"]
    end

    test "is empty for nil or an empty string" do
      assert Policy.granted(nil) == []
      assert Policy.granted("") == []
    end
  end

  describe "authorize_scopes/3" do
    setup do: rules()

    test "no granted scope is refused with both", %{rules: r} do
      assert {:error, ["mcp:read", "mcp:write"]} = Policy.authorize_scopes(r, nil, [])
    end

    test "a write tool needs mcp:write", %{rules: r} do
      assert {:error, ["mcp:write"]} = Policy.authorize_scopes(r, call("add_note"), ["mcp:read"])
      assert :ok = Policy.authorize_scopes(r, call("add_note"), ["mcp:write"])
    end

    test "write does not imply read", %{rules: r} do
      assert {:error, ["mcp:read"]} =
               Policy.authorize_scopes(r, call("list_notes"), ["mcp:write"])
    end

    test "a skill request needs mcp:read, other resource reads need any scope", %{rules: r} do
      for body <- [
            rpc("skills/list", %{}),
            rpc("skills/get", %{"uri" => "skill://notes/SKILL.md"}),
            rpc("resources/read", %{"uri" => "skill://notes/SKILL.md"}),
            rpc("resources/directory/read", %{"uri" => "skill://notes"})
          ] do
        assert {:error, ["mcp:read"]} = Policy.authorize_scopes(r, body, ["mcp:write"])
        assert :ok = Policy.authorize_scopes(r, body, ["mcp:read"])
      end

      assert :ok =
               Policy.authorize_scopes(
                 r,
                 rpc("resources/directory/read", %{"uri" => "file:///x"}),
                 ["mcp:write"]
               )
    end

    test "a batch is refused when any member is", %{rules: r} do
      assert {:error, ["mcp:write"]} =
               Policy.authorize_scopes(
                 r,
                 %{"_json" => [call("list_notes"), call("add_note")]},
                 ["mcp:read"]
               )
    end

    # Arbor (http_plug.ex parsed_json_body/2) unwraps "_json" only when it is
    # the body's one key; any other body is dispatched as one request.
    test "a body with a key beside _json is checked as one request", %{rules: r} do
      body = Map.put(call("add_note"), "_json", [])
      assert {:error, ["mcp:write"]} = Policy.authorize_scopes(r, body, ["mcp:read"])
    end

    test "a non-list _json as the only key is checked as the request", %{rules: r} do
      body = %{"_json" => call("add_note")}
      assert {:error, ["mcp:write"]} = Policy.authorize_scopes(r, body, ["mcp:read"])
    end

    test "a nested list in a batch is not a call, as Arbor does not dispatch it", %{rules: r} do
      assert :ok = Policy.authorize_scopes(r, %{"_json" => [[call("add_note")]]}, ["mcp:read"])
    end

    test "malformed bodies need only any scope and never raise", %{rules: r} do
      for body <- [
            nil,
            "x",
            %{},
            %{"method" => "tools/call"},
            %{"method" => "tools/call", "params" => %{"name" => 7}},
            call("no_such_tool"),
            %{"method" => "tools/list"},
            %{"_json" => [1, nil]}
          ] do
        assert :ok = Policy.authorize_scopes(r, body, ["mcp:read"])
      end
    end
  end

  describe "authorize_permissions/3" do
    setup do: rules()

    test "a tool with permission: nil is allowed", %{rules: r} do
      assert :ok = Policy.authorize_permissions(r, call("whoami", 1), scope([]))
    end

    test "a held permission is allowed", %{rules: r} do
      assert :ok = Policy.authorize_permissions(r, call("list_notes", 1), scope(["members:view"]))
    end

    test "a missing permission is reported with the request id", %{rules: r} do
      assert {:error, [%{id: 9, tool: "add_note", permission: "members:invite"}]} =
               Policy.authorize_permissions(r, call("add_note", 9), scope(["members:view"]))
    end

    test "an owner is gated by resolved permissions and not granted superadmin rules", %{rules: r} do
      assert :ok =
               Policy.authorize_permissions(r, call("add_note", 1), %Scope{
                 owner?: true,
                 permissions: MapSet.new(["members:invite"])
               })

      assert {:error, [%{id: 2, tool: "add_note", permission: "members:invite"}]} =
               Policy.authorize_permissions(r, call("add_note", 2), %Scope{
                 owner?: true,
                 permissions: MapSet.new(["members:view"])
               })

      {:ok, admin_rules} = Policy.build(AdminServer, :admin)

      assert {:error, [%{id: 1, tool: "admin_ping", permission: nil}]} =
               Policy.authorize_permissions(
                 admin_rules,
                 call("admin_ping", 1),
                 %Scope{user: %User{superadmin: false}, owner?: true}
               )

      assert :ok =
               Policy.authorize_permissions(
                 admin_rules,
                 call("admin_ping", 1),
                 %Scope{user: %User{superadmin: true}}
               )
    end

    test "a batch reports every refused call", %{rules: r} do
      assert {:error, [%{id: 2, tool: "add_note"}]} =
               Policy.authorize_permissions(
                 r,
                 %{"_json" => [call("list_notes", 1), call("add_note", 2)]},
                 scope(["members:view"])
               )

      assert {:error, [%{id: 1, tool: "list_notes"}, %{id: 2, tool: "add_note"}]} =
               Policy.authorize_permissions(
                 r,
                 %{"_json" => [call("list_notes", 1), call("add_note", 2)]},
                 scope([])
               )
    end

    test "a body with a key beside _json is checked as one request", %{rules: r} do
      body = Map.put(call("add_note", 3), "_json", [])

      assert {:error, [%{id: 3, tool: "add_note", permission: "members:invite"}]} =
               Policy.authorize_permissions(r, body, scope(["members:view"]))
    end

    test "a non-list _json as the only key is checked as the request", %{rules: r} do
      body = %{"_json" => call("add_note", 4)}

      assert {:error, [%{id: 4, tool: "add_note"}]} =
               Policy.authorize_permissions(r, body, scope(["members:view"]))
    end

    test "malformed bodies are allowed and never raise", %{rules: r} do
      for body <- [
            nil,
            "x",
            %{},
            %{"method" => "tools/call", "params" => %{"name" => 7}},
            call("no_such_tool", 1),
            %{"_json" => [1, nil]}
          ] do
        assert :ok = Policy.authorize_permissions(r, body, scope([]))
      end
    end
  end

  describe "authorize_methods/2" do
    setup do: rules()

    test "a call to a known tool and other tool methods are allowed", %{rules: r} do
      for body <- [
            call("list_notes"),
            %{"jsonrpc" => "2.0", "id" => 1, "method" => "tools/list"},
            %{"jsonrpc" => "2.0", "id" => 1, "method" => "initialize"},
            %{"jsonrpc" => "2.0", "method" => "notifications/initialized"}
          ] do
        assert :ok = Policy.authorize_methods(r, body)
      end
    end

    test "skill:// reads and directory reads pass; other directory reads are refused",
         %{rules: r} do
      for body <- [
            rpc("skills/list", %{}),
            rpc("skills/get", %{"uri" => "skill://notes/SKILL.md"}),
            rpc("resources/read", %{"uri" => "skill://notes/references/a.md"}),
            rpc("resources/directory/read", %{"uri" => "skill://notes"})
          ] do
        assert :ok = Policy.authorize_methods(r, body)
      end

      assert {:error, [%{code: -32_002, message: "Resource not found: file:///x"}]} =
               Policy.authorize_methods(
                 r,
                 rpc("resources/directory/read", %{"uri" => "file:///x"})
               )
    end

    test "a call to a tool with no rule is refused as an unknown tool", %{rules: r} do
      assert {:error, [%{id: 5, code: -32_602, message: "Unknown tool: no_such_tool"}]} =
               Policy.authorize_methods(r, call("no_such_tool", 5))
    end

    test "resources/read of a declared view passes; of any other URI it is not found", %{rules: r} do
      read = fn uri ->
        %{
          "jsonrpc" => "2.0",
          "id" => 3,
          "method" => "resources/read",
          "params" => %{"uri" => uri}
        }
      end

      assert :ok = Policy.authorize_methods(r, read.("ui://notes/board.html"))

      for uri <- ["fixture://secret", "ui://other/view.html"] do
        assert {:error, [%{id: 3, code: -32_002, message: "Resource not found: " <> ^uri}]} =
                 Policy.authorize_methods(r, read.(uri))
      end
    end

    test "a view's URI cannot be called as a tool", %{rules: r} do
      assert {:error, [%{code: -32_602}]} =
               Policy.authorize_methods(r, call("ui://notes/board.html", 4))
    end

    test "resources/list passes", %{rules: r} do
      assert :ok =
               Policy.authorize_methods(r, %{
                 "jsonrpc" => "2.0",
                 "id" => 1,
                 "method" => "resources/list"
               })
    end

    for method <- [
          "resources/templates/list",
          "resources/subscribe",
          "prompts/get",
          "tasks/get",
          "tasks/list"
        ] do
      test "#{method} is refused as a method not found", %{rules: r} do
        body = %{"jsonrpc" => "2.0", "id" => 3, "method" => unquote(method), "params" => %{}}

        assert {:error,
                [%{id: 3, code: -32_601, message: "Method not found: " <> unquote(method)}]} =
                 Policy.authorize_methods(r, body)
      end
    end

    test "a batch reports every refused member", %{rules: r} do
      body = %{
        "_json" => [
          call("list_notes", 1),
          call("ghost", 2),
          %{"jsonrpc" => "2.0", "id" => 3, "method" => "prompts/list"}
        ]
      }

      assert {:error, [%{id: 2, code: -32_602}, %{id: 3, code: -32_601}]} =
               Policy.authorize_methods(r, body)
    end

    test "malformed bodies pass through for Arbor to answer and never raise", %{rules: r} do
      for body <- [
            nil,
            "x",
            7,
            [],
            %{},
            %{"method" => "tools/call"},
            %{"method" => "tools/call", "params" => "x"},
            %{"method" => "tools/call", "params" => %{"name" => 7}},
            %{"method" => 7},
            %{"_json" => [1, nil, "x"]},
            %{"_json" => "x"}
          ] do
        assert :ok = Policy.authorize_methods(r, body)
      end
    end
  end

  defp rules do
    {:ok, rules} = Policy.build(GoodBase.MCPFixtures.Server)
    %{rules: rules}
  end

  defp scope(permissions), do: %Scope{permissions: MapSet.new(permissions), owner?: false}

  defp rpc(method, params),
    do: %{"jsonrpc" => "2.0", "id" => 1, "method" => method, "params" => params}

  defp call(name, id \\ 1) do
    %{
      "jsonrpc" => "2.0",
      "id" => id,
      "method" => "tools/call",
      "params" => %{"name" => name, "arguments" => %{}}
    }
  end
end
