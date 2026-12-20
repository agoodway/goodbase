defmodule GoodBase.MCP.NativePolicyTest do
  use GoodBase.DataCase, async: false
  import GoodBase.AuthorizationFixtures
  alias GoodBase.{Accounts, AccountsFixtures, Authorization, Hooks, MCP, Plugins, TestEnv}
  alias GoodBase.Accounts.Scope
  alias GoodBase.MCP.{CompositeServer, Context, Policy, Result}

  defmodule Member do
    use GoodBase.MCP.Tools
    access "inspect_records", scope: :read, permission: nil

    tool "inspect_records", "Inspect account records" do
      run(fn _, state -> {:ok, Result.ok(%{}), state} end)
    end
  end

  defmodule Admin do
    use GoodBase.MCP.Tools
    access "inspect_server", scope: :read, superadmin: true

    tool "inspect_server", "Inspect server" do
      run(fn _, state -> {:ok, Result.ok(%{}), state} end)
    end
  end

  @record %{
    id: "demo.policy",
    activation: :installation,
    app: :demo_policy,
    entry: __MODULE__,
    grants: [],
    allowed_kinds: [:mcp_component]
  }
  def manifest do
    %{
      "id" => @record.id,
      "version" => "1.0.0",
      "format" => 1,
      "host_api" => "~> 1.0",
      "requires" => [],
      "services" => [],
      "schema" => nil,
      "handlers" => []
    }
  end

  def handle(_, _, _, _), do: :ok

  def registrations do
    for {key, module} <- [{"records", Member}, {"server", Admin}] do
      options =
        if Process.get(:unbound), do: %{module: module}, else: %{module: module, policy: "access"}

      %{kind: :mcp_component, key: key, capability: key, owns: true, options: options}
    end
  end

  setup do
    old = Hooks.runtime()

    :ok =
      :application.load(
        {:application, :demo_policy, [vsn: ~c"1.0.0", modules: [__MODULE__, Member, Admin]]}
      )

    on_exit(fn ->
      :persistent_term.put(Hooks, old)
      Application.unload(:demo_policy)
    end)

    policies = %{
      {:mcp_component, "records", "access"} => %{
        "inspect_records" => {:member, :read}
      },
      {:mcp_component, "server", "access"} => %{
        "inspect_server" => {:superadmin, :read}
      }
    }

    config = Application.fetch_env!(:goodbase, Plugins)

    TestEnv.put_env_on_exit(
      :goodbase,
      Plugins,
      Keyword.merge(config, admitted: [Map.put(@record, :registration_policies, policies)])
    )

    TestEnv.put_env_on_exit(:goodbase, MCP, enabled: true, admin_server: :composite)
    :ok
  end

  test "a nil permission requires an exact grant" do
    Process.put(:unbound, true)
    assert_raise ArgumentError, ~r/account permission/, &Plugins.candidate/0
    Process.delete(:unbound)

    TestEnv.merge_keyword_env(:goodbase, Plugins,
      admitted: [
        Map.put(@record, :registration_policies, %{
          {:mcp_component, "records", "access"} => %{"other" => {:member, :read}},
          {:mcp_component, "server", "access"} => %{"inspect_server" => {:superadmin, :read}}
        })
      ]
    )

    assert_raise ArgumentError, ~r/host policy/, &Plugins.candidate/0
  end

  test "member tools require the current account and connect permission" do
    %{user: user, account: account} = member_with_template_role("owner")
    scope = account_scope_fixture(user, account)
    check = install(:account, "inspect_records")
    check.(scope, true)
    check.(%{scope | account: AccountsFixtures.account_fixture()}, false)
    assert {:ok, _} = Authorization.set_account_permissions(account, :custom, [])
    check.(scope, false)
  end

  test "admin tools reject members and stale or impersonating administrators" do
    admin = AccountsFixtures.superadmin_fixture()
    scope = Scope.for_user(admin)
    member = AccountsFixtures.user_fixture()
    check = install(:admin, "inspect_server")
    check.(Scope.for_user(member), false)
    check.(scope, true)
    check.(%{scope | impersonator: member}, false)
    assert {:ok, _} = Accounts.set_superadmin(admin, false)
    check.(scope, false)
  end

  defp install(audience, name) do
    Hooks.validate!()
    assert {:ok, _} = Plugins.Host.sync()
    assert Member in MCP.components()
    refute Admin in MCP.components()
    assert Admin in MCP.admin_components()

    {server, modules} =
      if audience == :admin, do: {MCP.admin_server(), [Admin]}, else: {MCP.server(), [Member]}

    {:ok, rules} = Policy.build(server, audience, modules)
    key = if audience == :admin, do: :admin_rules, else: :rules
    previous = :persistent_term.get({Policy, key}, nil)

    on_exit(fn ->
      if previous, do: Policy.store(previous, audience), else: Policy.clear(audience)
    end)

    Policy.store(rules, audience)
    {:ok, state} = CompositeServer.init({server, modules})

    fn scope, permitted ->
      ctx = %Context{scope: scope, oauth_scopes: ["mcp:read"]}
      assert Policy.callable?(rules, name, ctx) == permitted
      assert {:ok, %{tools: tools}} = MCP.Catalog.select(state.catalog.tools, [], rules, ctx, %{})
      assert Enum.any?(tools, &(&1.name == name)) == permitted
      refute Policy.callable?(rules, name, %{ctx | oauth_scopes: []})

      request = %Arbor.MCP.Server.RequestContext{
        method: "tools/call",
        request_id: 1,
        request?: true,
        era: :legacy,
        application_context: ctx
      }

      Arbor.MCP.Server.Context.with_context(request, fn ->
        assert {:ok, tool, _} = CompositeServer.handle_get_tool(name, state)
        assert not is_nil(tool) == permitted

        assert match?({:ok, _, _}, CompositeServer.handle_call_tool(name, %{}, state)) ==
                 permitted
      end)
    end
  end
end
