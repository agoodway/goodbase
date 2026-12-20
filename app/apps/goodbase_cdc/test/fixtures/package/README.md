# CDC archive proof

Run from a clean upstream `app/` with fetched dependencies and the
[package harness prerequisites](../../../../goodbase/test/fixtures/plugins/app_packages/README.md).
Use a private scratch directory outside the checkout. Only the disposable
consumer may use this replication login and create synthetic tables or slots.

```bash
set -euo pipefail
TMPDIR=$(mktemp -d "$HOME/gb-cdc.XXXXXXXX")
export ERL_FLAGS='+S 4' TMPDIR
export MIX_BUILD_PATH="$TMPDIR/build" MIX_TEST_PARTITION="cdc$$"
x=apps/goodbase/test/fixtures/plugins/app_packages
(
  source "$x/postgres.sh"
  root=$(mktemp -d)
  bash "$x/baseline.sh" cdc "$root" "gb_base_cdc_$$"
  bash "$x/build.sh" cdc "$root"
  for s in fresh upgrade excluded removed; do
    bash "$x/consume.sh" cdc "$root" "gb_cdc_${s}_$$" "$s"
  done
  bash "$x/compare.sh" cdc "$root"
)
rm -rf -- "${TMPDIR:?}"
```

## Installation and selection

The shared staging definition reads the CDC Mix project, packages `lib` and
`priv`, and omits the umbrella application callback. The disposable host
pins the extracted archive as a local Git dependency, compiles it in prod
and supplies GoodBase Core `~> 0.1.0` with its PgFlow dependency. WalEx is
pinned to `4.10.0`. There are no assets or Web registrations. This proof
does not require a public registry release.

Use the [host configuration](../../../../goodbase/test/fixtures/plugins/app_packages/cdc/install.exs)
in the consumer. Omit the scenario condition for a normal installation.
Set measured shutdown budgets for the deployment. Remove the umbrella CDC
app and its workload source before adding the archive. Run
`mix run --no-start -e ':ok = GoodBase.Release.migrate()'` before startup.
Keep the original three public migrations under GoodBase.Repo even while
admission is disabled.

Capture defaults to disabled. Follow the [CDC runbook](../../../README.md)
to provision the permanent slot and explicit publication, configure the
verified connection, tables and destinations, and set `enabled: true`.
Select `GOODBASE_WORKLOADS=goodbase_cdc` for the reader, monitor and poller.
Set `reader: false` on additional polling nodes. The trigger destination
adds dispatch. Required startup validates the manifest and starts the
supervisor. Monitor slot health separately because connection is asynchronous.

For actions, configure [triggers](../../../TRIGGERS.md) and register
`config :goodbase, :extra_pgflow_jobs, cdc_actions: GoodBase.CDC.Triggers.ActionJob`
on both producers and workers. Select `goodbase:pgflow` on workers.
The proof checks availability through Dispatch.live?/0 with a paused local
action rule. It writes to a transactional synthetic sink, kills the reader,
then twice stops the runtime, commits while offline and resumes the same
slot. It checks confirmed feedback, receipt counts and delivered IDs.

## Exclusion and rollback

Stop capture and dispatch, remove the action registration and withhold the
plugin entry. Keep the Repo configuration while the dependency is installed.
To remove completely, remove the dependency and its configuration and rebuild.
Retain migration history, data and the original slot. Monitor retained WAL
throughout the outage. To roll back, restore the prior compatible archive
or umbrella owner alone with the same stream and verified slot continuity
before re-enabling writes and consumers. Follow the runbook for any gap.
