# Hook adoption checks

Run both gates from the repository root.

```sh
test/hooks_adoption/run local
test/hooks_adoption/run packaged
```

Use the repo toolchain, populated `app/deps`, local PostgreSQL on port 5432 with database creation rights for the test user, and Node with Playwright and its Chromium installed. The runner looks for the Node module beside the Playwright CLI or on `NODE_PATH`. With dependencies cached, set `HEX_OFFLINE=1` to use local Hex packages. No service credentials or running Goodbase server are needed.

Each run uses a temporary umbrella, separate Cargo and SPA builds, and two disposable UTC databases. The packaged run builds and unpacks Hex archives and removes the corresponding source fixtures from the copied host. Both modes must print `SURFACES passed`, reject the deliberately incompatible host API and missing migration wrapper, and finish with the same commerce result.

```text
RESULT AcmeLoyalty version=2 [["award", 8, 18], ["healthy", 10, 10], ["receipt", 1, 1]]
```

## One activation across five surfaces

[Surface acceptance](surfaces.exs) admits [SurfaceFixture.Loyalty](../../app/apps/goodbase/test/fixtures/surfaces/lib/loyalty.ex) once with its two MCP tools. LiveViewTest and the Phoenix MCP request helpers use the same host, user and accounts as the [Rust CLI and Chromium driver](clients.cjs). The clients send real HTTP requests to a loopback Bandit listener on an ephemeral port. A dedicated test VM shares a database connection without a wrapping sandbox transaction so activation changes commit.

1. An owner enables balance and adjustment for A in LiveView. The SPA opens Points through the visible dashboard link. LiveViewTest checks the same link and renders its target. B has no usable link, read, action or tool. B's manager can inspect the installed plugin and enable it independently at the end.
2. Keep the LiveView socket open without activation broadcasts, capture the CLI body and MCP call, and pause the browser's first adjustment POST. Disable and re-enable A through the CLI. Release the POST and submit the old requests. Check conflicts, redirect and tool failure, zero adjustment callbacks and unchanged stored data.
3. Submit one fresh adjustment per client. Assert four callbacks under A and the final stored marker. Revoke adjustment while retaining view permission. Check the open forms, replay the old LiveView token, submit through the SPA, CLI and MCP, and verify no additional writes. The SPA uses Tab and Enter at desktop width and at 400px with dark system preference. Its request log must contain exactly three submissions.
4. The [test SPA entry](spa.tsx) seeds the real auth store with tokens from the local OAuth PKCE helpers and disables notifications and realtime. Playwright serves the static Vite build. Login UI, LiveView browser JS, visual parity and a full accessibility audit are outside this gate. The fixture returns a fixed balance of 10 and echoes adjustments. The adapter records a marker on the disposable user to check persistence.

## Complementary checks

- [API](../../app/apps/goodbase_web/test/goodbase_web/controllers/api/v1/plugin_controller_test.exs) and [MCP](../../app/apps/goodbase_web/test/goodbase_web/mcp_plugin_test.exs) cover credential scopes, mixed batches, current grants, malformed inputs, redaction and generation checks.
- [Surface](../../app/apps/goodbase/test/goodbase/plugins/surfaces_test.exs) and [LiveView](../../app/apps/goodbase_web/test/goodbase_web/live/plugin_integration_test.exs) tests cover approval, a B-only outsider copying A's URL, worker leases, disable impact and deployment inventory.
- [Editor tests](../../app/apps/goodbase_web/test/goodbase_web/live/plugin_rules_live_test.exs) reopen saved predicates and revoke `hooks:manage_rules` before form submission and direct replacement.
- [Package tests](../../app/apps/goodbase/test/goodbase/plugins/package_test.exs) use the separate migrated commerce fixture for the 900-cent threshold, rule-only award, independent marker, duplicate delivery and unclaimed jobs after reactivation. [Host acceptance](acceptance.exs) exercises that fixture in the generated downstream app with migration wrappers, live subscriptions and PgFlow workers.

## Verification on 2026-12-13

Both commands passed with cached Hex packages. Each mode passed 25 core tests, 55 web tests and the combined surface scenario. Both produced the exact result above. The focused client checks passed 18 SPA tests and 8 CLI tests. The disposable SPA entry also passed TypeScript checks. Browser coverage used Node 26, Playwright 1.65.2 and headless Chromium.

## Independent checks

Run these from the repository root. The local PostgreSQL checks expect Goodbase extensions, UTC databases and database creation privileges. Keep the pinned Git baseline available for the upgrade and performance checks.

| Command | What to inspect |
| --- | --- |
| [`test/hooks_adoption/isolated`](isolated) | One test passes in each of two disposable databases. The cases cover the last invitation seat and a second BEAM node. Local Erlang distribution must be available. |
| [`test/hooks_adoption/optional`](optional) | Use a non-root account with `initdb`, `pg_ctl`, PostgreSQL client tools and the extensions available. The runner creates its own cluster with logical replication. It runs app-specific suites, then checks development boot with the default app set and with Issues alone alongside core and web. |
| [`test/hooks_adoption/bench 57c4a28`](bench.md) | Compare the integration baseline with the pinned pre-hooks commit. Omit the argument to measure the current commit. Review query counts and the variation between runs before drawing latency conclusions. |

To check one optional app in isolation, start with a clean test database and use the same selection for migration and tests. For example, from `app/` run the following for Realtime.

```sh
(
  unset GOODBASE_EXCLUDE_APPS
  export MIX_ENV=test GOODBASE_APPS=goodbase,goodbase_web,goodbase_realtime
  mix ecto.migrate
  mix test apps/goodbase_realtime/test/hook_adoption_test.exs
)
```

On 2026-12-13 all 19 adoption tests passed with each of the eleven optional apps selected separately. The optional runner passed 168 tests across its configurations and both development boot checks. The Realtime case also passed with the host live supervisor already running.
