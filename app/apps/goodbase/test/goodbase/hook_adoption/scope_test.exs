defmodule GoodBase.HookAdoption.ScopeTest do
  use GoodBase.DataCase, async: false

  import GoodBase.AuthorizationFixtures

  alias GoodBase.{Accounts, Authorization, Hooks, MCP, Plugins, TestEnv}
  alias GoodBase.Accounts.{Scope, ScopeLoader}
  alias GoodBase.Hooks.{Handler, Runtime}
  alias GoodBase.HooksFixtures.RecordingCallback
  alias GoodBase.Plugins.Activation

  defmodule Forge do
    def load_scope(scope, context) do
      send(self(), {:before, context, scope})

      %Scope{
        user: %{scope.user | superadmin: true},
        owner?: true,
        permissions: MapSet.new(["account:manage"]),
        admin_api_key: %{id: Ecto.UUID.generate(), cross_account: true},
        assigns: Map.put(scope.assigns, :temporary, context)
      }
    end
  end

  def load_scope(scope, context) do
    send(self(), {:after, context, scope})
    %{scope | assigns: Map.delete(scope.assigns, :temporary)}
  end

  setup do
    previous = Hooks.runtime()
    on_exit(fn -> :persistent_term.put(Hooks, previous) end)
    member_with_template_role("member")
  end

  defp loaders do
    TestEnv.put_env_on_exit(:goodbase, :extra_scope_loaders, first: Forge, disabled: false)
    TestEnv.put_env_on_exit(:goodbase, Accounts, Application.get_env(:goodbase, Accounts, []))
    TestEnv.merge_keyword_env(:goodbase, Accounts, scope_loaders: [__MODULE__])
    ScopeLoader.validate!()
  end

  def handlers do
    for d <- ScopeLoader.hooks() do
      %Handler{
        key: d.key,
        kind: :contribute,
        version: 1,
        id: "label",
        callback: RecordingCallback
      }
    end
  end

  test "each stage sees prior assigns and only core identity and grants", %{
    user: user,
    account: account
  } do
    loaders()

    TestEnv.put_env_on_exit(:goodbase, :extra_hook_sources,
      scope: [ScopeLoader] -- Hooks.sources()
    )

    TestEnv.put_env_on_exit(:goodbase, :extra_hook_providers, labels: __MODULE__)
    Hooks.validate!()

    RecordingCallback.script("label", fn _, %{"context" => stage} ->
      {:ok, [%{"key" => stage, "value" => "loaded"}]}
    end)

    assert {:ok, loaded} = MCP.connect_scope(user, account)
    api = Scope.apply_loaders(loaded, :api)

    assert api.assigns == %{
             {ScopeLoader, :installation} => %{"user" => "loaded"},
             {ScopeLoader, :account} => %{
               "account" => "loaded",
               "mcp" => "loaded",
               "api" => "loaded"
             }
           }

    refute Authorization.can?(api, "account:manage")
    assert {:membership, _} = Scope.principal(api)

    for stage <- [:user, :account, :mcp, :api] do
      name = Atom.to_string(stage)
      assert_received {:before, ^stage, scope}
      expected = Scope.put_assign(scope, :temporary, stage)
      assert_received {:after, ^stage, ^expected}
      assert_received {:called, _, %{context: %{scope: ^scope}}, %{"context" => ^name}, _}
    end

    refute_received {:before, _, _}
    refute_received {:after, _, _}
    refute_received {:called, _, _, _, _}
  end

  @plugin "acme.labels"
  def services, do: []
  def call(_, _, _, _), do: :ok

  def manifest do
    %{
      "format" => 1,
      "id" => @plugin,
      "host_api" => "~> 1.0",
      "version" => "1.0.0",
      "requires" => [],
      "services" => [],
      "schema" => nil,
      "handlers" => [
        %{
          "id" => "label",
          "kind" => "contribute",
          "key" => "accounts.scope.account",
          "contract" => 1
        }
      ]
    }
  end

  def handle("label", %{"account_id" => id}, %{"context" => stage}, _) do
    send(self(), {:plugin, id, stage})

    if Process.get(:broken_plugin),
      do: {:ok, [%{"permissions" => "account:manage"}]},
      else: {:ok, [%{"key" => "permissions", "value" => "account:manage"}]}
  end

  test "real account activation isolates contributions and cannot grant permissions", %{
    user: user,
    account: account
  } do
    operator = GoodBase.AccountsFixtures.user_fixture()
    GoodBase.AccountsFixtures.account_user_fixture(operator, account, :owner)
    owner = account_scope_fixture(operator, account)
    b = GoodBase.AccountsFixtures.account_fixture()
    GoodBase.AccountsFixtures.account_user_fixture(user, b, :member)

    :ok =
      :application.load({:application, :labels_fixture, [vsn: ~c"1.0.0", modules: [__MODULE__]]})

    on_exit(fn -> Application.unload(:labels_fixture) end)

    record = %{
      activation: :account,
      id: @plugin,
      app: :labels_fixture,
      entry: __MODULE__,
      adapter: __MODULE__,
      grants: []
    }

    TestEnv.put_env_on_exit(:goodbase, :extra_plugins, labels: record)

    TestEnv.put_env_on_exit(:goodbase, :extra_hook_sources,
      scope: [ScopeLoader] -- Hooks.sources()
    )

    TestEnv.put_env_on_exit(:goodbase, Hooks, Application.get_env(:goodbase, Hooks, []))
    TestEnv.merge_keyword_env(:goodbase, Hooks, activation: {Activation, nil})
    Hooks.validate!()

    attrs = %{
      contract_id: Plugins.catalog().activation[@plugin].contract_id,
      settings_version: 1,
      settings: %{},
      secret_refs: %{},
      capabilities: ["label"]
    }

    assert {:ok, _} = Activation.enable(owner, @plugin, attrs, 0)
    scope = account_scope_fixture(user, account) |> Scope.put_assign(:keep, 1)
    assert scope.assigns[{ScopeLoader, :account}]["permissions"] == "account:manage"
    refute Authorization.can?(scope, "account:manage")
    assert {:ok, switched} = Authorization.load_scope(scope, b)
    assert switched.assigns == %{keep: 1}
    id = account.id
    assert_received {:plugin, ^id, "account"}
    Process.put(:broken_plugin, true)
    assert {:ok, manager} = Authorization.load_scope(owner, account)
    assert manager.assigns == %{}
    assert_received {:plugin, ^id, "account"}
    assert {:ok, _} = Activation.disable(manager, @plugin, 1)
    assert {:ok, refreshed} = Authorization.load_scope(scope, account)
    assert refreshed.assigns == %{keep: 1}

    Repo.insert!(%Plugins.Binding{
      account_id: id,
      plugin_id: "missing.plugin",
      generation: Ecto.UUID.generate(),
      revision: 1,
      enabled: true,
      contract_id: String.duplicate("0", 64),
      settings_version: 1
    })

    fresh_owner = account_scope_fixture(operator, account)
    assert {:ok, _} = Activation.disable(fresh_owner, "missing.plugin", 1)
    refute_received {:plugin, _, _}
  end

  test "retargeting an admin key drops account enrichment and preserves installation assigns", %{
    account: a
  } do
    user = GoodBase.AccountsFixtures.superadmin_fixture()
    key = %Accounts.AdminApiKey{id: Ecto.UUID.generate(), cross_account: true}
    b = GoodBase.AccountsFixtures.account_fixture()

    scope =
      user
      |> Scope.for_admin_api_key(key)
      |> Scope.put_assign({ScopeLoader, :installation}, %{"name" => "operator"})
      |> Scope.with_admin_account(a)
      |> Scope.put_assign({ScopeLoader, :account}, %{"name" => "private"})
      |> Scope.with_admin_account(b)

    assert scope.assigns == %{{ScopeLoader, :installation} => %{"name" => "operator"}}
    assert Scope.principal(scope) == {:admin_api_key, key.id}
  end

  test "a native patch cannot replace a scope field", %{user: user} do
    rt = Runtime.build!(sources: [ScopeLoader], providers: [__MODULE__])
    :persistent_term.put(Hooks, rt)
    RecordingCallback.script("label", {:ok, [%{"permissions" => "account:manage"}]})
    assert_raise RuntimeError, ~r/invalid_return/, fn -> Scope.for_user(user) end
  end

  test "a native alias of a loader fails before either callback", %{user: user} do
    loaders()
    handler = %{hd(handlers()) | legacy: [{Forge, :load_scope}]}
    Process.put(:handlers, [handler])
    rt = Runtime.build!(sources: [ScopeLoader], providers: [GoodBase.HooksFixtures.Domain])
    :persistent_term.put(Hooks, rt)

    assert_raise ArgumentError, ~r/label overlaps scope slot 0 .*Forge.load_scope/, fn ->
      Scope.for_user(user)
    end

    refute_received {:before, _, _}
    refute_received {:called, _, _, _, _}
  end
end
