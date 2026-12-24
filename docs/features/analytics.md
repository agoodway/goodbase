# Analytics

`apps/goodbase_analytics` is optional. It records page views and events on
every page with [GoodAnalytics](https://github.com/agoodway/goodanalytics),
which keeps visitors, sessions and events in Postgres, in the
`good_analytics` schema. Nothing is sent to a third party.

GoodAnalytics files everything under a workspace, a UUID. All traffic on the
app's pages goes into the app workspace, `GoodBase.Analytics.app_workspace_id/0`.
An account's workspace ID is the account's ID.

It plugs into every page through `goodbase_web`'s config hooks, set in
`config/config.exs`:

| Hook | What it adds |
|------|--------------|
| `:browser_plugs` | GoodAnalytics' tracking plug: the visitor cookies and the traffic source. `referrer_policy: false` keeps the app's own `strict-origin-when-cross-origin` |
| `:root_head` | The browser client, which records a page view on load and on every LiveView navigation |
| `:pre_parser_plugs` | The client's endpoint at `/ga/t`, and its scripts at `/ga/js` |
| `:extra_browser_routers`, `:admin_nav`, `:dashboard_nav`, `:extra_permission_features` | The reports at `/admin/analytics` and `/dashboard/accounts/<slug>/analytics`, their nav items, and `analytics:view` |

The endpoint always records into the app workspace. It never reads the
`workspace_id` a payload names, so a page cannot write into another
workspace.

Visitors become users at sign-up and log-in. `GoodBase.Analytics.Identity`
handles two telemetry events, which your app can handle too:
`[:goodbase, :accounts, :user_registered]` records a `lead` for the new
user, and `[:goodbase_web, :user_auth, :logged_in]` identifies the visitor
the browser's tracking cookies name as the user. GoodAnalytics then merges
the two, so the page views before sign-up, and the source that brought the
visitor, belong to the user.

An account's workspace holds a second copy of what its members do on its
pages. `GoodBase.AnalyticsWeb.AccountTracking`, an `:account_on_mount`
hook, records each account page view there, LiveView navigations included,
on the server. The account sees its members' activity, and the app
workspace still holds every view once.

Custom events go to the app workspace and, from an account page, to the
account's. Record one three ways:

* From server code, with `GoodBase.Analytics.track/4`:

      GoodBase.Analytics.track(scope, "report_exported", %{"format" => "csv"})

* From an account page's template, by pushing `analytics:track`. `name` is
  the event's name and the other values its properties; the account hook
  handles it, so the LiveView needs no code:

      <.button phx-click={JS.push("analytics:track", value: %{name: "report_exported", format: "csv"})}>

* From any page's JavaScript, with the browser client:

      GoodAnalytics.track("custom", {event_name: "chart_zoomed", properties: {range: "7d"}})

  The account's copy is made only for a signed-in member of the account the
  page's URL names.

Event names and properties from a browser get GoodAnalytics' limits: a name
of up to 100 bytes, and up to 50 properties with scalar values. A failure
to record is logged without failing the page or the caller.

Nothing is recorded anywhere for a session that impersonates a user: its
pages leave the browser client out, `/ga/t` answers its requests with `204`
and records nothing (for a tab that loaded the client before the
impersonation began), and the server records nothing for it. Support work
is not the user's activity.

### Reports

Superadmins see the app workspace's report at `/admin/analytics`: visitors,
page views, sessions, engagement, a chart per day (per week over 90 days),
and the top sources, entry pages, devices, countries and custom events. Days
are UTC days. The page comes from the app's own browser router,
`GoodBase.AnalyticsWeb.Router` (see `GoodBaseWeb.BrowserRouter`).

Each account's report is at `/dashboard/accounts/<slug>/analytics`, for
members who hold `analytics:view`; Admin holds it by default, and a migration
grants it to the Admin role of accounts made before it. The account report
leaves out sources, since members arrive from inside the app, and engaged
sessions and session length, since the account's copy records no engagement
pings. It shows aggregates only, never what one member did.

The report is a LiveComponent, `GoodBase.AnalyticsWeb.Report`, so any page
can show it for a workspace, with `sections` naming what to show:

    <.live_component
      module={GoodBase.AnalyticsWeb.Report}
      id="analytics-report"
      workspace_id={GoodBase.Analytics.app_workspace_id()}
    />

It draws with `bar_chart/1` and `bar_list/1` from `GoodBaseWeb.Components.Charts`,
which any page can use for its own numbers.

### Setting it up

`mix setup` runs the migration that creates its tables. GoodAnalytics parses
browsers and devices with user agent databases; download them once with
`mix ua_inspector.download --force`, or every visit reads as an unknown
device. They go in `_build`, so download them in the build that makes a
release. Production needs `GA_API_KEY_SECRET`, which signs GoodAnalytics'
referral cookie; generate one with `mix phx.gen.secret`.

When an update to GoodAnalytics changes its schema, add a migration to
`apps/goodbase_analytics/priv/repo/migrations` that calls
`GoodAnalytics.Migration.up()` again. It applies only the versions the
database lacks.

### Removing it

Delete `apps/goodbase_analytics`, remove the config lines that name
`good_analytics`, `goodbase_analytics`, `ua_inspector` or
`GoodBase.AnalyticsWeb`, and the `analytics:` entries of `goodbase_web`'s
hooks (in `config.exs`, `dev.exs`, `test.exs` and `runtime.exs`), then run `mix deps.unlock --unused`. An existing database
keeps the `good_analytics` schema, which does no harm.

