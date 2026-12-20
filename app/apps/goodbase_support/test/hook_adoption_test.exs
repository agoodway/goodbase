defmodule GoodBase.Support.HookAdoptionTest do
  use ExUnit.Case, async: false
  import GoodBase.TestEnv

  alias GoodBase.{
    Authorization,
    CatalogContributions,
    FeatureFlags,
    Notifications,
    Storage,
    Support,
    Templates
  }

  defmodule Neighbor do
    def key, do: "downstream"
    def name, do: "Downstream"
    def permissions, do: []
  end

  test "support catalogs resolve once and reject the same native contribution" do
    key = :extra_permission_features
    put_env_on_exit(:goodbase, key, Application.fetch_env!(:goodbase, key))
    merge_keyword_env(:goodbase, key, neighbor: Neighbor)

    for {site, catalog, list, mod} <- [
          {"authorization.features", Authorization.Catalog, :features, Support.Permissions},
          {"notifications.sources", Notifications.Catalog, :sources, Support.Notifications},
          {"templates.sources", Templates.Catalog, :sources, Support.EmailTemplates},
          {"feature_flags.sources", FeatureFlags.Catalog, :sources, Support.FeatureFlagSource},
          {"storage.uploaders", Storage.Catalog, :uploaders, Support.Storage.Screenshots},
          {"storage.uploaders", Storage.Catalog, :uploaders, Support.Storage.Attachments}
        ] do
      assert Enum.count(apply(catalog, list, []), &(&1 == mod)) == 1

      CatalogContributions.with_snapshot(%{site => %{entries: [mod]}}, fn ->
        assert_raise ArgumentError,
                     ~r/contribution .*Support.* overlaps legacy slot/,
                     &catalog.validate!/0
      end)
    end

    merge_keyword_env(:goodbase, key, support: false)
    refute Support.Permissions in Authorization.Catalog.features()
    assert Neighbor in Authorization.Catalog.features()
  end
end
