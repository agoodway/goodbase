defmodule GoodBaseWeb.MCPPluginTest do
  use GoodBaseWeb.MCPCase, async: false

  alias Arbor.MCP.Server.{Context, RequestContext, Runtime}

  alias GoodBase.{
    Authorization,
    Hooks,
    MCP,
    MCPEnv,
    MCPPluginTools,
    Plugins,
    Repo,
    TestEnv
  }

  alias GoodBase.Accounts.Scope
  alias GoodBase.AccountsFixtures
  alias GoodBase.MCP.{CompositeServer, Policy}
  alias GoodBase.MCPFixtures.NoteTools
  alias GoodBase.Plugins.{Administration, Host}

  @id "acme.loyalty"
  @entry SurfaceFixture.Loyalty
  @compile {:no_warn_undefined, SurfaceFixture.Loyalty}
  @balance "loyalty_balance"
  @adjust "loyalty_adjust"
  @extension "example.org/loyalty"

  def declarations do
    %{server_extensions: %{@extension => %{value: %{}, requires: [@balance]}}}
  end

  defmodule CustomServer do
    use GoodBase.MCP.Server,
      name: "custom",
      version: "1.0",
      page_size: 2,
      components: [GoodBase.MCPPluginTools, GoodBase.MCPFixtures.NoteTools]
  end

  defmodule Resource do
    use GoodBase.MCP.Tools

    access("points://balance",
      kind: :resource,
      scope: :read,
      permission: "plugin:acme.loyalty:view"
    )

    resource "points://balance", "Points" do
      read(fn _, state -> {:ok, "points", state} end)
    end
  end

  defmodule Prompt do
    use GoodBase.MCP.Tools
    access("prompt:points", kind: :prompt, scope: :read, permission: "plugin:acme.loyalty:view")

    prompt "points", "Points" do
      render(fn _, state -> {:ok, "points", state} end)
    end
  end

  defmodule ReplaceGeneration do
    def call(_, request, next) do
      next.(
        put_in(
          request.arguments["generation"],
          Application.fetch_env!(:goodbase, :mcp_fresh_generation)
        )
      )
    end
  end

  def authorize(_, "plugin:acme.loyalty:view", %{operation: "balance", channel: :mcp}), do: :allow
  def authorize(_, "plugin:" <> _, _), do: :deny
  def authorize(_, _, _), do: :continue

  defmodule Middleware do
    def call(_, request, next) do
      next.(%{request | arguments: Map.put(request.arguments, "account_id", "sentinel")})
    end
  end

  def services, do: []
  def call(_, _, _, _), do: :ok
  def surface_operations, do: ~w(balance adjust)

  def extensions, do: @entry.mcp_extensions()

  def surface(op, scope, ref, input) do
    NoteTools.ran(op, {ref.account_id, input})
    if op == "adjust", do: Repo.update!(Ecto.Changeset.change(scope.user, metadata: input))

    if input["points"] == -1,
      do: {:ok, %{"secret" => "sentinel"}},
      else: @entry.handle(op, %{"account_id" => ref.account_id}, input, nil)
  end

  setup_all do
    path =
      System.get_env(
        "GOODBASE_SURFACE_PACKAGE",
        Path.expand("../../../goodbase/test/fixtures/surfaces", __DIR__)
      )

    [{@entry, _}] = Code.compile_file("lib/loyalty.ex", path)
    :ok = :application.load({:application, :mcp_fixture, [vsn: ~c"1.1.0", modules: [@entry]]})
    MCPEnv.put_extra_mcp_components([])
    old = Hooks.runtime()

    record = %{
      id: @id,
      app: :mcp_fixture,
      entry: @entry,
      adapter: __MODULE__,
      grants: [],
      activation: :account
    }

    TestEnv.put_env_on_exit(:goodbase, Plugins, admitted: [record])
    Hooks.validate!()

    try do
      MCPEnv.put_mcp_env(server: CustomServer, components: [MCPPluginTools])
      TestEnv.put_env_on_exit(:goodbase, :extra_mcp_extensions, loyalty: __MODULE__)
      :ok = Supervisor.terminate_child(GoodBase.Supervisor, MCP.Supervisor)
      {:ok, _} = Supervisor.restart_child(GoodBase.Supervisor, MCP.Supervisor)
    after
      on_exit(fn ->
        :persistent_term.put(Hooks, old)
        Application.unload(:mcp_fixture)
        :code.purge(@entry)
        :code.delete(@entry)
      end)
    end

    :ok
  end

  setup :setup_mcp_account

  setup %{user: user, account: account} = tags do
    NoteTools.observe()
    scope = account_scope_fixture(user, account)

    mode = Map.get(tags, :activation, :account)

    if mode != :account do
      old = Hooks.runtime()
      on_exit(fn -> :persistent_term.put(Hooks, old) end)
      [record] = Application.fetch_env!(:goodbase, Plugins)[:admitted]
      TestEnv.put_env_on_exit(:goodbase, Plugins, admitted: [%{record | activation: mode}])
      Hooks.validate!()
      assert {:ok, _} = Host.sync()
    end

    attrs = %{
      contract_id: Plugins.catalog().activation[@id].contract_id,
      settings_version: 1,
      settings: %{},
      secret_refs: %{},
      capabilities: ~w(balance adjust)
    }

    if mode == :account do
      assert {:ok, _} = Administration.enable(scope, @id, attrs, 0)
    end

    if mode == :managed do
      admin = Scope.for_user(AccountsFixtures.superadmin_fixture())
      assert {:ok, _} = Host.assign(admin, account.id, @id, attrs, 0)
    end

    assert {:ok, %{generation: g}} =
             Plugins.Activation.resolve({:account, account.id}, @id, "balance")

    %{scope: scope, attrs: attrs, generation: g}
  end

  defp rpc(mcp, body, status \\ 200),
    do: post_mcp(build_conn(), mcp.account, mcp.token, body) |> json_response(status)

  defp adjust(g), do: %{"points" => 7, "generation" => g}

  for mode <- [:installation, :managed] do
    @tag activation: mode
    test "MCP reads and writes use #{mode} authority without account management", %{
      scope: scope,
      mcp: mcp,
      generation: generation
    } do
      assert {:ok, []} = Administration.list(scope)
      assert {:error, :not_found} = Administration.get(scope, @id)

      assert %{"data" => %{"points" => 10}, "generation" => ^generation} =
               call_tool(mcp, @balance)

      assert %{"data" => %{"points" => 7}} = call_tool(mcp, @adjust, adjust(generation))
    end
  end

  test "MCP off hides bridges without modifying the running policy", %{scope: scope, mcp: mcp} do
    rules = Policy.rules()
    MCPEnv.put_mcp_env(enabled: false)
    refute MCPPluginTools in MCP.components()
    refute MCP.admin_enabled?()
    assert [] == MCP.tools(scope)
    assert [] == MCP.children()
    assert Policy.rules() == rules
    assert post_mcp(build_conn(), mcp.account, mcp.token, call(@balance, 1)).status == 404
    refute_received {:mcp_tool_ran, _, _}
  end

  test "rejects absent, legacy and mismatched bindings at startup" do
    assert {:error, _} = Policy.build(MCP.DefaultServer)
    assert {:ok, _} = Policy.build(MCP.DefaultServer, :account, [MCPPluginTools])
    old = Hooks.runtime()
    on_exit(fn -> :persistent_term.put(Hooks, old) end)

    for {field, value} <- [
          {"tool", "list_notes"},
          {"kind", "read"},
          {"permission", "plugin:acme.loyalty:view"},
          {"version", 2},
          {"input", %{"points" => "boolean"}},
          {"output", %{}}
        ] do
      :persistent_term.put(
        Hooks,
        put_in(old.plugins.activation[@id].surface.operations["adjust"][field], value)
      )

      assert {:error, message} = Policy.build(CustomServer)
      assert message =~ "acme.loyalty.surfaces.adjust"
    end
  end

  test "a changed contract cannot dispatch through the previous bridge", %{mcp: mcp} do
    old = Hooks.runtime()
    on_exit(fn -> :persistent_term.put(Hooks, old) end)

    :persistent_term.put(
      Hooks,
      put_in(old.plugins.activation[@id].surface.operations["balance"]["version"], 2)
    )

    assert %{"result" => %{"isError" => true}} = rpc(mcp, call(@balance, 1))
    refute_received {:mcp_tool_ran, _, _}
  end

  test "plugin grants cannot authorize a resource or prompt" do
    for component <- [Resource, Prompt] do
      assert {:error, "plugin permission on non-tool" <> _} =
               Policy.build(CustomServer, :account, [component])
    end
  end

  test "missing optional provider removes only its dependent bridge" do
    old = Hooks.runtime()
    on_exit(fn -> :persistent_term.put(Hooks, old) end)

    reduced =
      update_in(old.plugins.activation[@id].surface, fn surface ->
        %{
          surface
          | operations: Map.delete(surface.operations, "adjust"),
            missing: %{"adjust" => "optional.shop"}
        }
      end)

    :persistent_term.put(Hooks, reduced)
    assert {:ok, rules} = Policy.build(CustomServer)
    assert rules[@balance] && rules["list_notes"]
    refute rules[@adjust]
  end

  test "operation policy uses its resource on discovery and dispatch", %{
    scope: scope,
    mcp: mcp,
    generation: g
  } do
    TestEnv.put_env_on_exit(:goodbase, :extra_authorization_policies, mcp: __MODULE__)
    assert Enum.any?(MCP.tools(scope), &(&1.name == @balance and &1.allowed?))
    refute Enum.any?(MCP.tools(scope), &(&1.name == @adjust))
    assert %{"generation" => ^g} = call_tool(mcp, @balance)
    assert %{"error" => %{"code" => -32_003}} = rpc(mcp, call(@adjust, 1, adjust(g)))
    refute_received {:mcp_tool_ran, "adjust", _}
  end

  test "custom server filters before paging and lookup for inactive accounts", %{
    scope: a,
    mcp: mcp
  } do
    %{mcp: other, user: user} = setup_mcp_account(%{})
    b = account_scope_fixture(user, other.account)
    assert Enum.count(MCP.tools(a), &(&1.name == @balance)) == 1
    refute Enum.any?(MCP.tools(b), &(&1.name in [@balance, @adjust]))

    assert %{"result" => %{"tools" => tools, "nextCursor" => cursor}} =
             rpc(other, request(1, "tools/list"))

    assert Enum.map(tools, & &1["name"]) == ~w(add_note list_notes)

    assert %{"result" => %{"tools" => [%{"name" => "whoami"}]}} =
             rpc(other, request(2, "tools/list", %{"cursor" => cursor}))

    assert %{"error" => %{"code" => -32_602}} =
             rpc(mcp, request(3, "tools/list", %{"cursor" => cursor}))

    assert %{"result" => %{"nextCursor" => active_cursor}} = rpc(mcp, request(4, "tools/list"))

    assert %{"result" => %{"tools" => [%{"name" => @adjust}, %{"name" => @balance}]}} =
             rpc(mcp, request(5, "tools/list", %{"cursor" => active_cursor}))

    assert %{"notes" => []} = call_tool(other, "list_notes")
    assert_received {:mcp_tool_ran, "list_notes", _}

    assert [%{"error" => _}, %{"error" => %{"code" => -32_602}}] =
             rpc(other, [call("list_notes", 1), call(@balance, 2)])

    assert %{"error" => "invalid_token"} =
             rpc(%{other | token: mcp.token}, call(@balance, 3), 401)

    refute_received {:mcp_tool_ran, _, _}

    {:ok, state} = CompositeServer.init({CustomServer, []})

    for {scope, expected} <- [{a, true}, {b, false}] do
      ctx = %RequestContext{
        method: "tools/call",
        request_id: 1,
        request?: true,
        era: :modern,
        application_context: %MCP.Context{scope: scope, oauth_scopes: ["mcp:read"]}
      }

      Context.with_context(ctx, fn ->
        assert {:ok, tool, _} = CompositeServer.handle_get_tool(@balance, state)
        assert is_map(tool) == expected
        assert {:ok, nil, _} = CompositeServer.handle_get_tool(@adjust, state)
      end)
    end
  end

  test "disabling loyalty invalidates cursors and removes its extension without a restart", %{
    scope: scope,
    mcp: mcp
  } do
    {:ok, runtime} = Runtime.ref(MCP.Runtime)
    path = mcp_path(mcp.account)
    session = legacy_session(path, mcp.token)

    modern = fn id, params -> rpc(mcp, request(id, "tools/list", params)) end

    legacy = fn id, params ->
      post_legacy_mcp(session, mcp.token, id, "tools/list", params) |> json_response(200)
    end

    assert %{"result" => discovery} = rpc(mcp, request(1, "server/discover"))

    for info <- [discovery, session.initialize] do
      assert info["capabilities"]["extensions"] == %{@extension => %{}}
    end

    active =
      for list <- [modern, legacy] do
        assert %{"result" => %{"nextCursor" => cursor}} = list.(2, %{})

        assert %{"result" => %{"tools" => [%{"name" => @adjust}, %{"name" => @balance}]}} =
                 list.(3, %{"cursor" => cursor})

        {list, cursor}
      end

    assert {:ok, _} = Administration.disable(scope, @id, 1)

    for {list, cursor} <- active do
      assert %{"error" => %{"code" => -32_602}} = list.(4, %{"cursor" => cursor})
      assert %{"result" => %{"tools" => tools, "nextCursor" => fresh}} = list.(5, %{})
      assert Enum.map(tools, & &1["name"]) == ~w(add_note list_notes)
      assert %{"result" => last} = list.(6, %{"cursor" => fresh})
      assert [%{"name" => "whoami"}] = last["tools"]
      refute last["nextCursor"]
    end

    # Legacy discovery is negotiated only at initialization, unlike tools/list.
    fresh = legacy_session(path, mcp.token)
    assert %{"result" => updated} = rpc(mcp, request(7, "server/discover"))

    for {before, current} <- [{discovery, updated}, {session.initialize, fresh.initialize}] do
      assert current["capabilities"] == Map.delete(before["capabilities"], "extensions")
    end

    assert {:ok, ^runtime} = Runtime.ref(MCP.Runtime)
    assert delete_legacy_session(session, mcp.token).status == 204
    assert delete_legacy_session(fresh, mcp.token).status == 204
  end

  test "scopes and current Owner cap protect every batch member", %{
    scope: scope,
    mcp: mcp,
    generation: g
  } do
    batch = [call(@balance, 1), call(@adjust, 2, adjust(g))]

    for grant <- ["mcp:read", "mcp:write"] do
      token = access_token(scope.user, mcp.account, scope: grant)
      assert %{"error" => "insufficient_scope"} = rpc(%{mcp | token: token}, batch, 403)
    end

    assert {:ok, _} =
             Authorization.set_account_permissions(scope.account, :custom, [
               "mcp:connect",
               "plugin:acme.loyalty:view"
             ])

    assert [%{"error" => _}, %{"error" => %{"code" => -32_003}}] = rpc(mcp, batch)
    refute_received {:mcp_tool_ran, _, _}
    refute Enum.any?(MCP.tools(scope), &(&1.name == @adjust))
    assert %{"generation" => ^g} = call_tool(mcp, @balance)
    Repo.delete!(scope.account_user)
    refute Enum.any?(MCP.tools(scope), &(&1.name == @balance))
    assert post_mcp(build_conn(), mcp.account, mcp.token, call(@balance, 1)).status == 404
  end

  test "plugin tools refuse a service account and stay out of its list", %{
    mcp: mcp,
    generation: g
  } do
    token = service_account_api_key_fixture(mcp.account, scopes: ["mcp:read", "mcp:write"])
    service = %{mcp | token: token}

    for body <- [call(@balance, 1), call(@adjust, 2, adjust(g))] do
      assert %{"error" => %{"code" => -32_003}} = rpc(service, body)
    end

    refute_received {:mcp_tool_ran, _, _}
    assert %{"result" => %{"tools" => tools}} = rpc(service, request(3, "tools/list"))
    assert Enum.map(tools, & &1["name"]) == ["whoami"]
  end

  test "generation fences writes, including stale batches", %{
    scope: scope,
    mcp: mcp,
    attrs: attrs
  } do
    assert %{"data" => %{"points" => 10}, "generation" => g} = call_tool(mcp, @balance)
    assert_received {:mcp_tool_ran, "balance", _}
    assert {:ok, _} = Administration.disable(scope, @id, 1)
    assert {:ok, %{generation: fresh}} = Administration.enable(scope, @id, attrs, 2)
    assert %{"result" => %{"isError" => true}} = rpc(mcp, call(@adjust, 1, adjust(g)))

    assert [%{"error" => _}, %{"error" => _}] =
             rpc(mcp, [call(@adjust, 1, adjust(fresh)), call(@adjust, 2, adjust(g))])

    refute_received {:mcp_tool_ran, _, _}
    assert Repo.reload!(scope.user).metadata == scope.user.metadata
    assert %{"data" => %{"points" => 7}} = call_tool(mcp, @adjust, adjust(fresh))
    assert_received {:mcp_tool_ran, "adjust", {id, %{"points" => 7}}}
    assert id == scope.account.id
    assert Repo.reload!(scope.user).metadata == %{"points" => 7}
    refute_received {:mcp_tool_ran, _, _}
  end

  test "middleware cannot replace the submitted generation", %{
    mcp: mcp,
    scope: scope,
    generation: g
  } do
    TestEnv.put_env_on_exit(:goodbase, :mcp_fresh_generation, g)
    MCPEnv.put_mcp_env(middleware: [ReplaceGeneration])

    assert %{"result" => %{"isError" => true}} =
             rpc(mcp, call(@adjust, 1, adjust(Ecto.UUID.generate())))

    refute_received {:mcp_tool_ran, _, _}
    assert Repo.reload!(scope.user).metadata == scope.user.metadata
  end

  test "invalid callback output rolls back and stays out of the response", %{
    mcp: mcp,
    scope: scope,
    generation: g
  } do
    reply = rpc(mcp, call(@adjust, 1, %{adjust(g) | "points" => -1}))
    assert %{"result" => %{"isError" => true}} = reply
    refute inspect(reply) =~ "sentinel"
    assert_received {:mcp_tool_ran, "adjust", _}
    assert Repo.reload!(scope.user).metadata == scope.user.metadata
  end

  test "closed argument schema holds after middleware", %{mcp: mcp, generation: g} do
    for args <- [
          %{"points" => 1},
          Map.put(adjust(g), "_meta", %{}),
          %{adjust(g) | "points" => "7"},
          Map.put(adjust(g), "account_id", "sentinel")
        ] do
      assert %{"error" => %{"code" => -32_602}} = rpc(mcp, call(@adjust, 1, args))
    end

    MCPEnv.put_mcp_env(middleware: [Middleware])
    response = rpc(mcp, call(@adjust, 1, adjust(g)))
    assert %{"result" => %{"isError" => true}} = response
    refute inspect(response) =~ "sentinel"
    refute_received {:mcp_tool_ran, _, _}
  end
end
