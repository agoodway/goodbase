# A compile-time dependency only, so start it for the HTTP tests.
{:ok, _} = Application.ensure_all_started(:goodbase_web)

ExUnit.start()
GoodBase.FeatureTags.configure_exclusions()
Ecto.Adapters.SQL.Sandbox.mode(GoodBase.Repo, :manual)

for {key, entries} <- [
      browser_plugs: [analytics: {GoodAnalytics.Core.Tracking.Plug, referrer_policy: false}],
      pre_parser_plugs: [
        analytics_beacon: {GoodBase.AnalyticsWeb.Beacon, []},
        analytics_js:
          {Plug.Static,
           [
             at: "/ga/js",
             from: {:good_analytics, "priv/static/js"},
             only: ~w(good-analytics.js thumbmark.js vendor)
           ]}
      ],
      root_head: [analytics: {GoodBase.AnalyticsWeb.Head, :script}],
      account_on_mount: [analytics: GoodBase.AnalyticsWeb.AccountTracking],
      extra_browser_routers: [analytics: GoodBase.AnalyticsWeb.Router],
      admin_nav: [analytics: [label: "Analytics", path: "/admin/analytics"]],
      dashboard_nav: [
        account: [
          items: [
            analytics: [
              label: "Analytics",
              icon: "hero-chart-bar",
              path: "/dashboard/accounts/:account_slug/analytics",
              permission: "analytics:view"
            ]
          ]
        ]
      ]
    ] do
  GoodBase.TestEnv.merge_keyword_env(:goodbase_web, key, entries)
end

GoodBase.TestEnv.merge_keyword_env(:goodbase, :extra_permission_features,
  analytics: GoodBase.Analytics.Permissions
)

# config/test.exs leaves identification off for the same reason.
GoodBase.Analytics.Identity.attach()

# Later umbrella suites share this VM, and some commit users outside the sandbox.
ExUnit.after_suite(fn _ -> :telemetry.detach(GoodBase.Analytics.Identity) end)
