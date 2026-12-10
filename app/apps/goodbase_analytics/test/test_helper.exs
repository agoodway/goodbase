# A compile-time dependency only, so start it for the HTTP tests.
{:ok, _} = Application.ensure_all_started(:goodbase_web)

ExUnit.start()
GoodBase.FeatureTags.configure_exclusions()
Ecto.Adapters.SQL.Sandbox.mode(GoodBase.Repo, :manual)

# config/test.exs leaves the analytics hooks off so the other apps' tests run
# without this app. Turn them on as config/config.exs does.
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
      admin_nav: [analytics: [label: "Analytics", path: "/admin/analytics"]]
    ] do
  Application.put_env(
    :goodbase_web,
    key,
    Keyword.merge(Application.get_env(:goodbase_web, key, []), entries)
  )
end

Application.put_env(:goodbase, :extra_permission_features,
  analytics: GoodBase.Analytics.Permissions
)

# The permission feature and the sidebar item are off in config/test.exs too.
Application.put_env(
  :goodbase_web,
  :dashboard_nav,
  Config.Reader.merge(
    [goodbase_web: [dashboard_nav: Application.get_env(:goodbase_web, :dashboard_nav)]],
    goodbase_web: [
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
    ]
  )[:goodbase_web][:dashboard_nav]
)

# config/test.exs leaves identification off for the same reason.

GoodBase.Analytics.Identity.attach()
