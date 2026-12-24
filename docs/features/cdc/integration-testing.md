# Cross-feature regression

Run this suite against a disposable local PostgreSQL cluster and a private build directory. The [integration runner](https://github.com/agoodway/goodbase/blob/main/app/scripts/wave3/integration_test.exs) commits across `Repo` connections, creates a permanent logical slot, runs PgFlow, and starts a second BEAM VM over standard I/O. Run it separately from the umbrella test suite because it leaves committed fixtures behind. Use a fresh database on every run.

1. Follow the [CDC database prerequisites](README.md#host-configuration). Configure logical WAL, bounded slot retention, a localhost TLS certificate signed by a test CA, and a non-superuser replication role named `cdc_reader` with the test password `unused`. Keep the cluster private. The test `Repo` needs DDL and slot administration privileges. Confirm that the test `Repo` host, port, and database point to this disposable cluster. If you use a custom port, set the `Repo` port in a private copy of the test configuration.
2. Enable Realtime alongside core and web in a disposable Goodbase host. Select and register the [CDC umbrella app](README.md) and install the [Routines plugin](https://github.com/agoodway/goodbase-plugin-routines) there. Use the default test OAuth and MCP services. This suite needs no provider credentials and makes no paid calls. From `app/`, run the following commands with `CDC_TEST_CA` set to your local test CA file:

```sh
export MIX_ENV=test MIX_TEST_PARTITION="_wave3_$(date +%s)"
export MIX_BUILD_ROOT="$(mktemp -d)" CDC_TEST_CA=/path/to/test-ca.crt
mix ecto.create && mix ecto.migrate && mix run scripts/wave3/integration_test.exs
```

3. Expect two passing tests. The local Jido test verifies inline transaction ownership, single-attempt execution, and wrapped error reasons. Its synthetic failures can emit error logs. Confirm that no test replication slot remains before discarding the cluster. If a run stops early, inspect active readers and dispose of the entire test cluster. Never run this script against a shared publication or a deployed database.

The second test races two independent reservations for the last account allowance. The peer claims the winner and then exits before providing settlement evidence. A real WAL commit creates one empty realtime projection and three trigger intents, while a rolled-back insert creates none. A signed OAuth subscription receives the invalidation hint, and MCP exposes only the delegated owner's approved fields. Locking that membership revokes realtime delivery and hides the summary. The delegated job stops, the service job commits once, and the service action cannot spend the held allowance. Aging the claim moves it into uncertain exposure, and a synthetic lookup confirms it once without resending. Because the peer exits right after a committed claim, this test does not measure network partition timing or prove real provider deduplication.

Run the ordinary logical replication regressions in a separate fresh database from `app/` with `GOODBASE_APPS=all mix test apps/goodbase_cdc/test --include logical`. You can omit `GOODBASE_APPS=all` if `goodbase_cdc` is already selected in `app/user_apps.exs`. Run the umbrella and web checks separately. See [workflow setup](triggers.md), [summary policy](routine-summaries.md), and [subscription configuration](../realtime.md).
