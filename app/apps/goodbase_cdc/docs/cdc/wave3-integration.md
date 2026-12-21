# Cross-feature regression

Use a disposable local PostgreSQL cluster and a private build directory. The
[runner](https://github.com/agoodway/goodbase/blob/main/app/scripts/wave3/integration_test.exs) commits across Repo
connections, creates a permanent logical slot, runs PgFlow and starts a second
BEAM VM over standard I/O. Run it separately from umbrella tests. It intentionally
leaves committed fixtures. Use a new database on every run.

1. Follow the [CDC database prerequisites](../../README.md#host-configuration).
   Use logical WAL, bounded slot retention, a localhost TLS certificate signed by
   a test CA, and a non-superuser replication role named `cdc_reader` with the
   test password `unused`. Keep the cluster private. The test Repo needs DDL and
   slot administration privileges. Verify that the test Repo host, port and
   database point to this disposable cluster. For a custom port, set the Repo
   port explicitly in a private copy of test configuration.
2. Enable Realtime alongside core and web in a disposable Goodbase host. Select and register the [CDC umbrella app](../../README.md) and install the [Routines plugin](https://github.com/agoodway/goodbase-plugin-routines) there. Use the default test OAuth and
   MCP services. No provider credentials or paid calls are needed. From `app/`
   run the following with the CA path set to your local file.

```sh
export MIX_ENV=test MIX_TEST_PARTITION="_wave3_$(date +%s)"
export MIX_BUILD_ROOT="$(mktemp -d)" CDC_TEST_CA=/path/to/test-ca.crt
mix ecto.create && mix ecto.migrate && mix run scripts/wave3/integration_test.exs
```

3. Expect two passing tests. The local Jido test checks inline transaction ownership, one attempt and wrapped error reasons. Its synthetic failures may produce error logs. Confirm no test slot remains before discarding
   the cluster. If interrupted, inspect active readers and dispose of the entire
   test cluster. Never run this on a shared publication or a deployed database.

The test races two independent reservations for the last account allowance.
The peer claims the winner, then exits before providing evidence. A real WAL
commit creates one empty realtime projection and three intents. A rolled-back
insert creates none. A signed OAuth subscription receives the hint. MCP exposes
only the delegated owner's approved fields. Locking that membership revokes
delivery and hides the summary. The delegated job stops, the service job commits
once and the service action cannot spend the held allowance. Aging the claim
moves it into uncertain exposure. A synthetic lookup confirms it once without
a resend. The peer exits after a committed claim, so this scenario does not
measure network partition timing or prove actual provider deduplication.

Run the ordinary logical regressions in another fresh database with
`mix test apps/goodbase_cdc/test --include logical`. Run the full umbrella and
web checks separately. See [workflow setup](../../TRIGGERS.md),
[summary policy](routine-summaries.md) and
[subscription configuration](../../../goodbase_realtime/README.md).
