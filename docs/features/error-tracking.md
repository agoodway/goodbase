# Error tracking

`apps/goodbase_issues` is optional. It captures unhandled server exceptions
(Phoenix, LiveView, PgFlow jobs and OTP crashes) and browser JavaScript errors,
groups them by SHA-256 fingerprint in local Postgres (`issues_errors` and
`issues_occurrences`), and displays them to superadmins at `/admin/errors`.

Local error tracking works out of the box with no external service. Set
`GOODISSUES_API_URL`, `GOODISSUES_API_KEY` and `GOODISSUES_PROJECT_ID` to also
forward the same normalized errors to GoodIssues Cloud via `goodissues_ex`,
independently of local Postgres writes.

Superadmins can toggle local storage (`issues:local_enabled`), browser error
capture (`issues:browser_enabled`), GoodIssues Cloud forwarding
(`issues:cloud_enabled`), and local retention length (`issues:retention_days`)
live at `/admin/settings` (`GoodBase.Issues.SettingsSource`), unless locked by
`ISSUES_LOCAL_ENABLED`, `ISSUES_BROWSER_ENABLED`, `ISSUES_CLOUD_ENABLED`, or
`ISSUES_RETENTION_DAYS`.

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

### Optional cloud monitors, OTel, Cloud IP blocker, and health endpoint

All Phase 2 agent modules are disabled by default and configured under
`:goodbase_issues` in `config/config.exs` or `config/runtime.exs`:

- **OpenTelemetry (`:otel`)**: set `otel: [enabled: true, service_name: "my-app"]`
  (defaults `ecto_repo_prefix: [:goodbase, :repo]`) and configure the
  `:opentelemetry` SDK exporter in `config/runtime.exs`. Active `trace_id` values
  are automatically recorded on local occurrences and cloud payloads.
- **System monitor (`:system_monitor`)**: BEAM + `:os_mon` threshold alerts to
  GoodIssues Cloud incidents (`enabled: true`, metric thresholds).
- **Network scanner (`:network_scanner`)**: loopback TCP port scan (`:deny` or
  `:allow`) reporting unexpected open ports as cloud incidents.
- **Heartbeat monitors (`:heartbeat_monitors`)**: periodic `:process_alive`,
  `{:call, msg}`, or allowlisted `{:mfa, mod, fun, args}` health checks pinging
  GoodIssues Cloud heartbeats.
- **Cloud IP blocker (`:cloud_ip_blocker`)**: cluster-aware leader fetches cloud
  provider CIDRs into `:persistent_term`; mount
  `issues_cloud_ip_blocker: {GoodBase.IssuesWeb.Plugs.CloudIPBlocker, []}` in
  `config :goodbase_web, :pre_parser_plugs` (uses `GoodBaseWeb.ClientIP`).
- **Health endpoint**: mount `GoodBase.IssuesWeb.HealthRouter` behind internal
  routing, or opt in via `issues_health: {GoodBase.IssuesWeb.Plugs.HealthForward, []}`
  in `:pre_parser_plugs` for `GET /gi/health`.

### Removing it

Delete `apps/goodbase_issues`, remove the config lines that name
`goodbase_issues`, `GoodBase.Issues`, or `GoodBase.IssuesWeb` (in `config.exs`,
`test.exs` and `runtime.exs`), then run `mix deps.unlock --unused` to drop
`goodissues_ex`, `iptrie`, and the OpenTelemetry packages from the lockfile.
The other apps do not name it.

