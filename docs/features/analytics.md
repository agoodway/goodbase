# Analytics

`apps/goodbase_analytics` is optional. It records page views and events on
every page with [GoodAnalytics](https://github.com/agoodway/goodanalytics),
which stores visitors, sessions, and events in Postgres inside the
`good_analytics` schema. It sends nothing to third parties.

GoodAnalytics stores all data under a workspace UUID. All traffic on the app's
pages goes into the app workspace, `GoodBase.Analytics.app_workspace_id/0`. Each
account's workspace ID is the account's ID.

The app attaches to every page through `goodbase_web` config hooks in
`config/config.exs`:

| Hook | What it adds |
|------|--------------|
| `:browser_plugs` | GoodAnalytics' tracking plug, which sets the visitor cookies and traffic source. Setting `referrer_policy: false` keeps the app's own `strict-origin-when-cross-origin` header. |
| `:root_head` | The browser client, which records a page view on load and on every LiveView navigation. |
| `:pre_parser_plugs` | The client endpoint at `/ga/t` and its scripts at `/ga/js`. |
| `:extra_browser_routers`, `:admin_nav`, `:dashboard_nav`, `:extra_permission_features` | The reports at `/admin/analytics` and `/dashboard/accounts/<slug>/analytics`, their navigation items, and `analytics:view`. |

The endpoint at `/ga/t` always records into the app workspace. It ignores any
`workspace_id` in the payload, so a page cannot write into another workspace.

Visitors link to users when they sign up and log in. `GoodBase.Analytics.Identity`
handles two telemetry events that your app can also subscribe to. On
`[:goodbase, :accounts, :user_registered]`, it records a `lead` event for the
new user. On `[:goodbase_web, :user_auth, :logged_in]`, it identifies the
visitor named by the browser's tracking cookies as the user. GoodAnalytics then
merges both records, so earlier page views and the referring source belong to
the user.

An account's workspace holds a second copy of what its members do on account
pages. `GoodBase.AnalyticsWeb.AccountTracking`, registered under
`:account_on_mount`, records each account page view on the server, including
LiveView navigations. The account sees its members' activity, while the app
workspace still records each view once.

Custom events go to the app workspace and, when sent from an account page, to
the account workspace. You can record custom events in three ways:

* From server code, call `GoodBase.Analytics.track/4`:

```elixir
GoodBase.Analytics.track(scope, "report_exported", %{"format" => "csv"})
```

* From an account page's template, push `analytics:track`. Set `name` to the
  event name and pass the remaining fields as properties. The account hook
  handles the event, so the LiveView needs no extra code:

```heex
<.button phx-click={JS.push("analytics:track", value: %{name: "report_exported", format: "csv"})}>
```

* From any page's JavaScript, call the browser client:

```js
GoodAnalytics.track("custom", {event_name: "chart_zoomed", properties: {range: "7d"}})
```

  The server writes the account copy only when the caller is a signed-in member
  of the account named in the page URL.

Browser event names and properties follow GoodAnalytics limits, with names of
1 to 100 bytes after trimming and up to 50 properties with string keys and
scalar (string, number, boolean, or nil) values. GoodBase logs recording
failures without failing the page or the caller.

GoodBase records nothing for an impersonation session. Impersonated pages leave
out the browser client, `/ga/t` answers requests with `204` and records nothing
(covering tabs opened before impersonation began), and the server skips all
tracking calls. Support work never mixes into the user's activity.

### Reports

Superadmins see the app workspace report at `/admin/analytics`. It shows
visitors, page views, sessions, engagement, a chart per day (or per week over
the 90-day range), and the top sources, entry pages, devices, countries, and
custom events. Days are UTC days. `GoodBase.AnalyticsWeb.Router` mounts the
admin and account report pages (see `GoodBaseWeb.BrowserRouter`).

Each account's report lives at `/dashboard/accounts/<slug>/analytics` for
members who hold `analytics:view`. The Admin role holds `analytics:view` by
default, and a migration grants it to the Admin role of accounts created before
analytics was enabled. The account report omits sources, because members arrive
from inside the app, and omits engaged sessions and session length, because the
account copy records no engagement pings. It shows aggregates only, never
individual member activity.

The report is the `GoodBase.AnalyticsWeb.Report` LiveComponent, so any page can
render it for a workspace and pass `sections` to choose which panels appear:

```heex
<.live_component
  module={GoodBase.AnalyticsWeb.Report}
  id="analytics-report"
  workspace_id={GoodBase.Analytics.app_workspace_id()}
/>
```

It draws charts with `bar_chart/1` and `bar_list/1` from
`GoodBaseWeb.Components.Charts`, which any page can reuse for its own metrics.

### Setting it up

`mix setup` runs the migrations that create the analytics tables. GoodAnalytics
parses browsers and devices with user agent databases. Download them once with
`mix ua_inspector.download --force`, or every visit reads as an unknown device.
Those files live in `_build`, so download them in the build that makes a
release. Production requires `GA_API_KEY_SECRET`, which signs GoodAnalytics'
referral cookie and hashes its API keys. Generate one with `mix phx.gen.secret`.

When a GoodAnalytics update changes its schema, add a migration under
`apps/goodbase_analytics/priv/repo/migrations` that calls
`GoodAnalytics.Migration.up()` again. It applies only the versions the database
does not have yet.

### Removing it

Exclude `:goodbase_analytics` in `app/user_apps.exs`
(`[exclude: [:goodbase_analytics]]`) to disable analytics without editing
upstream files. Upstream `config/config.exs`, `config/dev.exs`, and
`config/test.exs` already guard their analytics blocks with
`if app_enabled?.(:goodbase_analytics)`, and `config/runtime.exs` checks
`Application.spec(:goodbase_analytics) != nil` before requiring
`GA_API_KEY_SECRET`.

If you delete `apps/goodbase_analytics` permanently, remove any product config
lines in `config/user_app.exs` that reference it, then run
`mix deps.unlock --unused`. An existing database keeps the `good_analytics`
schema without affecting the rest of the app.

