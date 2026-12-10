# GoodBase.Issues

Optional. Captures server and browser errors locally under `/admin/errors`,
forwards them to GoodIssues Cloud when credentials are configured, and provides
opt-in cloud monitoring (`SystemMonitor`, `NetworkScanner`, `HeartbeatMonitor`),
OpenTelemetry auto-instrumentation (`Otel`), cloud IP range blocking
(`CloudIPBlocker` + `GoodBase.IssuesWeb.Plugs.CloudIPBlocker`), and a local
health endpoint (`GoodBase.IssuesWeb.HealthRouter`).

See "Error tracking" in the [umbrella README](../../README.md#error-tracking).
