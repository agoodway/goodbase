# Error tracking

`apps/goodbase_issues` is optional. It captures unhandled server exceptions from
Phoenix, LiveView, PgFlow jobs, and OTP crashes, along with browser JavaScript
errors. It groups them by SHA-256 fingerprint in local Postgres tables
(`issues_errors` and `issues_occurrences`) and displays them to superadmins at
`/admin/errors`.

Local error tracking works with no external service. Set `GOODISSUES_API_URL`,
`GOODISSUES_API_KEY`, and `GOODISSUES_PROJECT_ID` to forward the same normalized
errors to GoodIssues Cloud through `goodissues_ex`, independent of local
Postgres writes.

Superadmins can change local storage (`issues:local_enabled`), browser error
capture (`issues:browser_enabled`), GoodIssues Cloud forwarding
(`issues:cloud_enabled`), and local retention length (`issues:retention_days`,
default 30 days) live at `/admin/settings` through
`GoodBase.Issues.SettingsSource`, unless `ISSUES_LOCAL_ENABLED`,
`ISSUES_BROWSER_ENABLED`, `ISSUES_CLOUD_ENABLED`, or `ISSUES_RETENTION_DAYS`
locks them.

Report caught exceptions or messages manually with `GoodBase.Issues.report/3`
and `GoodBase.Issues.report_message/2`:

```elixir
try do
  ExternalApi.charge!(invoice)
rescue
  exception ->
    GoodBase.Issues.report(exception, __STACKTRACE__,
      context: %{"invoice_id" => invoice.id},
      account_id: scope.account.id,
      user_id: scope.user.id
    )

    {:error, :payment_failed}
end
```

### Optional cloud monitors, OTel, cloud IP blocker, and health endpoint

These optional modules start disabled by default. Configure them under
`:goodbase_issues` in `config/user_app.exs` or `config/user_app.runtime.exs`:

- **OpenTelemetry (`:otel`).** Set `otel: [enabled: true, service_name: "my-app"]`
  (which defaults `ecto_repo_prefix` to `[:goodbase, :repo]`) and configure the
  `:opentelemetry` SDK exporter in `config/user_app.runtime.exs`. GoodBase
  records active `trace_id` values on both local occurrences and cloud payloads.
- **System monitor (`:system_monitor`).** Set `enabled: true` and metric
  thresholds to send BEAM and `:os_mon` threshold alerts to GoodIssues Cloud
  incidents.
- **Network scanner (`:network_scanner`).** Run a periodic loopback TCP port
  scan in `:deny` or `:allow` mode and report unexpected open ports as cloud
  incidents.
- **Heartbeat monitors (`:heartbeat_monitors`).** Run periodic `:process_alive`,
  `{:call, msg}`, or `{:mfa, mod, fun, args}` health checks that ping GoodIssues
  Cloud heartbeats. List any MFA module under `heartbeat_allowed_mfa_modules: [...]`
  so validation permits it.
- **Cloud IP blocker (`:cloud_ip_blocker`).** A cluster-aware leader fetches
  cloud provider CIDRs into `:persistent_term`. Mount
  `issues_cloud_ip_blocker: {GoodBase.IssuesWeb.Plugs.CloudIPBlocker, []}` in
  `config :goodbase_web, :pre_parser_plugs`. The plug resolves client addresses
  through `GoodBaseWeb.ClientIP`.
- **Health endpoint.** Mount `GoodBase.IssuesWeb.HealthRouter` behind internal
  routing, or opt in by adding `issues_health: {GoodBase.IssuesWeb.Plugs.HealthForward, []}`
  to `:pre_parser_plugs` to expose `GET /gi/health`.

### Removing it

Exclude `:goodbase_issues` in `app/user_apps.exs` (`[exclude: [:goodbase_issues]]`)
to disable error tracking without editing upstream files. Upstream
`config/config.exs` and `config/test.exs` already guard their `:goodbase_issues`
blocks (including the optional `goodbase_runtime` integration) with
`if app_enabled?.(:goodbase_issues)`, and `config/runtime.exs` only reads
`ISSUES_*` and `GOODISSUES_*` environment variables when they are set.

If you delete `apps/goodbase_issues` permanently, remove any product config
lines that name `goodbase_issues`, `GoodBase.Issues`, or `GoodBase.IssuesWeb` in
`config/user_app.exs` and `config/user_app.runtime.exs`, then run
`mix deps.unlock --unused` to drop `goodissues_ex`, `iptrie`, and the
OpenTelemetry packages from `mix.lock`. The other apps do not call it directly.

