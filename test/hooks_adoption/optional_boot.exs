import ExUnit.Assertions

alias GoodBase.{Authorization, FeatureFlags, Notifications, Storage, Support, Templates}
alias GoodBaseWeb.{ApiRouter, BrowserRouter, CommandPalette}
alias GoodBaseWeb.Plugs.EndpointPlugs

:dev = Mix.env()
started = Enum.map(Application.started_applications(), &elem(&1, 0))
assert :goodbase_issues in started
assert GoodBase.IssuesWeb.Router in BrowserRouter.extra_routers()
head = Application.fetch_env!(:goodbase_web, :root_head)

case System.argv() do
  ["default"] ->
    for app <- [:goodbase_support, :goodbase_analytics, :goodbase_search, :goodbase_runtime] do
      assert app in started
    end

    for {entries, mod} <- [
          {Authorization.Catalog.features(), Support.Permissions},
          {Notifications.Catalog.sources(), Support.Notifications},
          {Templates.Catalog.sources(), Support.EmailTemplates},
          {FeatureFlags.Catalog.sources(), Support.FeatureFlagSource},
          {Storage.Catalog.uploaders(), Support.Storage.Attachments},
          {Storage.Catalog.uploaders(), Support.Storage.Screenshots},
          {BrowserRouter.extra_routers(), GoodBase.SupportWeb.Router},
          {CommandPalette.providers(), GoodBase.SearchWeb.Palette},
          {ApiRouter.routers(), GoodBase.SearchWeb.ApiRouter}
        ] do
      assert Enum.count(entries, &(&1 == mod)) == 1, "expected one #{inspect(mod)}"
    end

    for feature <- [
          Support.Permissions,
          GoodBase.Analytics.Permissions,
          GoodBase.Runtime.Production.Access.Permissions
        ] do
      snapshot = %{"authorization.features" => %{entries: [feature]}}

      GoodBase.CatalogContributions.with_snapshot(snapshot, fn ->
        assert_raise ArgumentError, ~r/overlaps legacy slot/, &Authorization.Catalog.validate!/0
      end)
    end

    assert head[:analytics] == {GoodBase.AnalyticsWeb.Head, :script}
    assert head[:runtime] == {GoodBase.Runtime.Observation.Views.Head, :root_head}

    assert Application.fetch_env!(:goodbase_web, :account_on_mount)[:analytics] ==
             GoodBase.AnalyticsWeb.AccountTracking

    nav = Application.fetch_env!(:goodbase_web, :admin_nav)
    assert nav[:system][:items][:search][:path] == "/admin/search"

    assert [GoodBase.SearchWeb.Router] ==
             Enum.filter(BrowserRouter.extra_routers(), fn router ->
               Phoenix.Router.route_info(router, "GET", "/admin/search", "localhost") != :error
             end)

  ["issues"] ->
    refute :goodbase_runtime in started
    refute Enum.any?(Authorization.Catalog.names(), &String.starts_with?(&1, "runtime:"))
    refute GoodBase.RuntimeWeb.ApiRouter in ApiRouter.routers()
    refute Enum.any?(ApiRouter.routes(), &String.starts_with?(&1.path, "/api/v1/runtime"))

    refute Enum.any?(
             EndpointPlugs.configured_plugs(),
             &(elem(&1, 0) == GoodBase.RuntimeWeb.Ingress)
           )

    refute head[:runtime]
    refute Application.get_env(:goodbase_issues, :trusted_failure_provider)
    assert Application.get_env(:goodbase_runtime, :extra_runtime_incident_sinks, []) == []
end

IO.puts("Verified development boot for #{System.argv()}")
