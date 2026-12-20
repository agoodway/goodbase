defmodule GoodBase.Plugins.ServiceAccessTest do
  # Not async: the plugin catalog is global.
  use GoodBase.DataCase, async: false

  import GoodBase.AccountsFixtures
  import GoodBase.AuthorizationFixtures

  alias GoodBase.{Authorization, Credentials, Hooks, MCP, Plugins, TestEnv}

  alias GoodBase.Accounts.ServiceAccount
  alias GoodBase.MCP.Result
  alias GoodBase.Plugins.{Access, Registration}

  @id "sample.access"
  @permission "files:view"

  defmodule Tools do
    use GoodBase.MCP.Tools

    access "sample_read", scope: :read, permission: "files:view"
    access "sample_people", scope: :read, permission: "files:view", service_account: false
    access "sample_manage", scope: :read, permission: "files:manage"

    tool "sample_read", "Read" do
      run(fn _, state -> {:ok, Result.ok(%{}), state} end)
    end

    tool "sample_people", "Read, people only" do
      run(fn _, state -> {:ok, Result.ok(%{}), state} end)
    end

    tool "sample_manage", "Manage" do
      run(fn _, state -> {:ok, Result.ok(%{}), state} end)
    end
  end

  defmodule Open do
    use GoodBase.MCP.Tools
    access "sample_open", scope: :read, permission: nil, service_account: true

    tool "sample_open", "Open to members" do
      run(fn _, state -> {:ok, Result.ok(%{}), state} end)
    end
  end

  def manifest do
    %{
      "format" => 1,
      "id" => @id,
      "version" => "1.0.0",
      "host_api" => "~> 1.0",
      "requires" => [],
      "handlers" => [],
      "services" => [],
      "schema" => nil
    }
  end

  def handle(_, _, _, _), do: :ok

  def validate!(_), do: :ok

  def registrations do
    [
      row(:mcp_component, "tools", %{module: Tools}),
      row(:mcp_component, "open", %{module: Open, policy: "access"}),
      row(:navigation, "page", %{permission: @permission, path: "/dashboard/sample"}),
      row(:browser_router, "browser", %{module: Tools, prefix: "/dashboard/sample"}),
      row(:api_router, "api", %{module: Tools, prefix: "/api/v1/sample"}),
      row(:channel, "channel", %{module: Tools, namespace: "sample"})
    ]
  end

  defp row(kind, key, options),
    do: %{kind: kind, key: key, capability: key, owns: true, options: options}

  setup do
    # Exit callbacks run in reverse: repair once the plugin is gone again.
    on_exit(&Plugins.Reconciler.repair/0)
    old = Hooks.runtime()
    kinds = registrations() |> Enum.map(& &1.kind) |> Enum.uniq()

    :ok =
      :application.load(
        {:application, :sample_access, [vsn: ~c"1.0.0", modules: [__MODULE__, Tools, Open]]}
      )

    on_exit(fn ->
      :persistent_term.put(Hooks, old)
      Application.unload(:sample_access)
    end)

    TestEnv.put_env_on_exit(:goodbase, Plugins,
      admitted: [
        %{
          id: @id,
          app: :sample_access,
          entry: __MODULE__,
          grants: [],
          activation: :installation,
          allowed_kinds: kinds,
          registration_policies: %{
            {:mcp_component, "open", "access"} => %{"sample_open" => {:member, :read}}
          }
        }
      ],
      registration_validators: Enum.map(kinds, &{&1, __MODULE__})
    )

    Hooks.validate!()
    assert {:ok, _} = Plugins.Host.sync()

    account = account_fixture()
    service = service_account_fixture(account, permissions: [@permission])
    {credential, token} = service_account_credential_fixture(service)

    %{
      account: account,
      service: service,
      credential: credential,
      scope: service_scope(token),
      rows: Map.new(Plugins.catalog().by_id[@id].registrations, &{&1.key, &1})
    }
  end

  defp service_scope(token) do
    assert {:ok, %{scope: scope}} = Credentials.authenticate_bearer(token, channel: :mcp)
    scope
  end

  defp rules do
    {:ok, rules} = MCP.Policy.build(MCP.DefaultServer, :account, [Tools, Open])
    assert %Registration{} = rules["sample_read"].registration
    rules
  end

  defp permitted?(name, scope), do: MCP.permitted?(name, rules()[name], scope)

  test "a service account is admitted to API routers and MCP components only", ctx do
    admitted =
      for {key, row} <- ctx.rows, {:ok, _} <- [Access.authorize(ctx.scope, row, @permission)] do
        key
      end

    assert Enum.sort(admitted) == ~w(api open tools)

    member = member_with_template_role("owner")
    scope = account_scope_fixture(member.user, member.account)
    for {_key, row} <- ctx.rows, do: assert({:ok, _} = Access.authorize(scope, row, @permission))
  end

  test "it needs the permission, in its own account", %{scope: scope, rows: rows} do
    assert {:error, :unavailable} = Access.authorize(scope, rows["tools"], "files:manage")

    without = service_scope(service_account_api_key_fixture(scope.account))
    assert {:error, :unavailable} = Access.authorize(without, rows["tools"], @permission)

    claimed = %{without | permissions: MapSet.new([@permission])}
    assert {:error, :unavailable} = Access.authorize(claimed, rows["tools"], @permission)

    moved = %{scope | account: account_fixture()}
    assert {:error, :unavailable} = Access.authorize(moved, rows["tools"], @permission)
  end

  test "unbound and mixed service scopes are refused", %{scope: scope, rows: rows} do
    for mixed <- [
          %{scope | service_credential: nil},
          %{scope | user: user_fixture()},
          %{scope | execution: %{}}
        ] do
      assert {:error, :unavailable} = Access.authorize(mixed, rows["tools"], @permission)
    end
  end

  test "revoking the key, the service account or the permission ends a pinned access", ctx do
    row = ctx.rows["tools"]
    assert {:ok, ref} = Access.authorize(ctx.scope, row, @permission)
    assert Access.current?(ref)

    assert {:ok, _} = Authorization.set_account_permissions(ctx.account, :custom, [])
    refute Access.current?(ref)
    assert {:ok, _} = Authorization.set_account_permissions(ctx.account, :custom, [@permission])
    assert Access.current?(ref)

    Repo.update_all(from(s in ServiceAccount, where: s.id == ^ctx.service.id),
      set: [status: :suspended]
    )

    refute Access.current?(ref)

    Repo.update_all(from(s in ServiceAccount, where: s.id == ^ctx.service.id),
      set: [status: :active]
    )

    assert Access.current?(ref)

    ctx.credential
    |> Ecto.Changeset.change(status: :revoked, revoked_at: DateTime.utc_now())
    |> Repo.update!()

    refute Access.current?(ref)
  end

  test "plugin tools follow the permission, service_account: false and nil permissions", ctx do
    assert permitted?("sample_read", ctx.scope)
    refute permitted?("sample_manage", ctx.scope)
    refute permitted?("sample_people", ctx.scope)
    refute permitted?("sample_open", ctx.scope)

    %{user: user, account: account} = member_with_template_role("owner")
    member = account_scope_fixture(user, account)

    for name <- ~w(sample_read sample_people sample_manage sample_open),
        do: assert(permitted?(name, member), name)
  end
end
