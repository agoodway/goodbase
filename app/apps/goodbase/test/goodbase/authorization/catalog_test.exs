defmodule GoodBase.Authorization.CatalogTest do
  use ExUnit.Case, async: false

  alias GoodBase.Authorization.{Catalog, Permission}

  alias GoodBase.Authorization.Features.{
    Account,
    Files,
    Hooks,
    Mcp,
    Members,
    Plugin,
    Plugins,
    Roles,
    ServiceAccounts,
    Views
  }

  alias GoodBase.AuthorizationFixtures.FixtureFeature

  defmodule DupA do
    @behaviour GoodBase.Authorization.Feature
    def key, do: "x"
    def name, do: "X"
    def permissions, do: [%Permission{name: "x:a", description: "A"}]
  end

  defmodule DupB do
    @behaviour GoodBase.Authorization.Feature
    def key, do: "x"
    def name, do: "X again"
    def permissions, do: [%Permission{name: "x:a", description: "A again"}]
  end

  defmodule BadPrefix do
    @behaviour GoodBase.Authorization.Feature
    def key, do: "billing"
    def name, do: "Billing"
    def permissions, do: [%Permission{name: "refunds:make", description: "Make refunds"}]
  end

  defmodule BadRole do
    @behaviour GoodBase.Authorization.Feature
    def key, do: "x"
    def name, do: "X"
    def permissions, do: [%Permission{name: "x:a", description: "A", default_roles: [:owner]}]
  end

  defp with_features(features) do
    original = Application.get_env(:goodbase, GoodBase.Authorization)
    on_exit(fn -> Application.put_env(:goodbase, GoodBase.Authorization, original) end)
    Application.put_env(:goodbase, GoodBase.Authorization, features: features)
  end

  # A user app's own features are configured too; these tests count on the
  # fixture feature alone.
  setup do
    GoodBase.TestEnv.put_env_on_exit(:goodbase, :extra_permission_features, [])
    with_features([FixtureFeature])
  end

  test "grouped/0 lists upstream features first, then the configured ones" do
    assert [
             {Members, _},
             {Roles, _},
             {Mcp, _},
             {Views, _},
             {Account, _},
             {ServiceAccounts, _},
             {Plugins, _},
             {Plugin, _},
             {Hooks, _},
             {Files, _},
             {FixtureFeature, _}
           ] =
             Catalog.grouped()

    with_features([DupA])

    assert Catalog.features() == [
             Members,
             Roles,
             Mcp,
             Views,
             Account,
             ServiceAccounts,
             Plugins,
             Plugin,
             Hooks,
             Files,
             DupA
           ]

    # Optional apps add features by key, ahead of the user app's; `false` removes one.
    restore = Application.get_env(:goodbase, :extra_permission_features)

    on_exit(fn ->
      if restore,
        do: Application.put_env(:goodbase, :extra_permission_features, restore),
        else: Application.delete_env(:goodbase, :extra_permission_features)
    end)

    Application.put_env(:goodbase, :extra_permission_features,
      optional: FixtureFeature,
      removed: false
    )

    assert Catalog.features() == [
             Members,
             Roles,
             Mcp,
             Views,
             Account,
             ServiceAccounts,
             Plugins,
             Plugin,
             Hooks,
             Files,
             FixtureFeature,
             DupA
           ]
  end

  test "an empty or missing config leaves only the upstream features" do
    with_features([])

    assert Catalog.features() == [
             Members,
             Roles,
             Mcp,
             Views,
             Account,
             ServiceAccounts,
             Plugins,
             Plugin,
             Hooks,
             Files
           ]

    Application.delete_env(:goodbase, GoodBase.Authorization)

    assert Catalog.features() == [
             Members,
             Roles,
             Mcp,
             Views,
             Account,
             ServiceAccounts,
             Plugins,
             Plugin,
             Hooks,
             Files
           ]

    assert Catalog.validate!() == :ok
  end

  test "names/0 holds every permission name" do
    assert MapSet.size(Catalog.names()) == 23
    assert "hooks:manage_rules" in Catalog.names()
    assert MapSet.member?(Catalog.names(), "fixture:restricted")
    assert MapSet.member?(Catalog.names(), "members:lock")
    assert MapSet.member?(Catalog.names(), "plugins:view")
    assert MapSet.member?(Catalog.names(), "plugins:manage")
  end

  test "templates come from default_roles" do
    assert Enum.sort(Catalog.template(:member)) ==
             [
               "files:delete",
               "files:upload",
               "files:view",
               "fixture:view",
               "mcp:connect",
               "members:view"
             ]

    assert "roles:manage" in Catalog.template(:admin)
    assert "members:impersonate" in Catalog.template(:admin)
    assert "views:manage" in Catalog.template(:admin)
    refute "views:manage" in Catalog.template(:member)
    refute "members:lock" in Catalog.template(:admin)
    refute "members:lock" in Catalog.template(:member)
    assert "account:manage" in Catalog.template(:admin)
    refute "account:manage" in Catalog.template(:member)
    assert "files:manage" in Catalog.template(:admin)
    refute "files:manage" in Catalog.template(:member)
    refute "fixture:restricted" in Catalog.template(:admin)
    refute "plugins:view" in Catalog.template(:admin)
    refute "plugins:manage" in Catalog.template(:admin)
  end

  test "fetch!/1 raises for a name outside the catalog" do
    assert Catalog.fetch!("roles:view") == "roles:view"

    assert_raise ArgumentError, ~s(unknown permission "roles:veiw"), fn ->
      Catalog.fetch!("roles:veiw")
    end
  end

  test "extra_permission_features merges independently of user features and skips false/nil" do
    original_extra = Application.get_env(:goodbase, :extra_permission_features)

    on_exit(fn ->
      if is_nil(original_extra),
        do: Application.delete_env(:goodbase, :extra_permission_features),
        else: Application.put_env(:goodbase, :extra_permission_features, original_extra)
    end)

    Application.put_env(:goodbase, :extra_permission_features,
      ext: DupA,
      disabled: false,
      unset: nil
    )

    with_features([FixtureFeature])

    assert Catalog.features() == [
             Members,
             Roles,
             Mcp,
             Views,
             Account,
             ServiceAccounts,
             Plugins,
             Plugin,
             Hooks,
             Files,
             DupA,
             FixtureFeature
           ]

    assert Catalog.validate!() == :ok

    Application.put_env(:goodbase, :extra_permission_features, bad: Roles)

    assert_raise ArgumentError, ~r/upstream features are always present/, &Catalog.validate!/0
  end

  describe "validate!/0" do
    test "accepts the configured catalog", do: assert(Catalog.validate!() == :ok)

    test "rejects an upstream feature listed in config" do
      with_features([Roles])
      assert_raise ArgumentError, ~r/upstream features are always present/, &Catalog.validate!/0
    end

    test "rejects a duplicate name" do
      with_features([DupA, DupB])
      assert_raise ArgumentError, ~r/duplicate permission "x:a"/, &Catalog.validate!/0
    end

    test "rejects a name without the feature's prefix" do
      with_features([BadPrefix])
      assert_raise ArgumentError, ~r/must start with "billing:"/, &Catalog.validate!/0
    end

    test "rejects a module that is not a feature" do
      with_features([String])

      assert_raise ArgumentError,
                   ~r/is not a GoodBase.Authorization.Feature/,
                   &Catalog.validate!/0
    end

    test "rejects an unknown default role" do
      with_features([BadRole])
      assert_raise ArgumentError, ~r/unknown default roles \[:owner\]/, &Catalog.validate!/0
    end
  end
end
