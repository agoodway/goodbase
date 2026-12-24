# Data migrations

From `app/`, run `mix goodbase.gen.data_migration backfill_contact_names --app my_app`.
Implement the generated batch and test in the downstream app. Add the printed
registration to `config/user_app.exs` and keep the bundled entries. Build the
release and inspect `bin/data-migrations plan` before [deployment](deployment.md).
An admitted plugin can supply definitions through its `:data_migration`
registration. The host must explicitly admit that capability. Keep the package
installed through completion or audited retirement of all unfinished versions.

## Choosing a contract

Use pre-deploy for bounded work compatible with the old fleet, post-deploy for
required work after replacement, background for incremental work and cleanup
for explicitly approved removals. Prefer expansion, backfill, verification and
a later cleanup release. Declare dependencies, including the owner's version.
A failed prerequisite blocks its dependents. Use `:once` for immutable
backfills, `:per_release` for drift repair and `:on_change` for desired-state
revisions. Register `:on_change` migrations in host `:extra_data_migrations`
using a 3-tuple `{owner, module, desired_state}` (not available to plugin
`:data_migration` registrations). Use `trigger: :manual` for reviewed work.
Put migration and plugin registrations in compile-time `config/user_app.exs`;
offline `bin/data-migrations plan` skips `config/user_app.runtime.exs` via
`GOODBASE_OFFLINE_PLAN=1`.

Keep one definition per file. List helper paths relative to it in `helpers`.
Checksums include these sources at compile time and work without source files
at runtime. Preserve old files and add a new version for changes. On drift,
recover the original artifact and compare the plan and registered modules.
Never rewrite stored checksums or delete ledger rows.

Database batches commit writes, processed count and a JSON cursor together.
Page by a unique stable key, scope every query to the intended account, and
advance the cursor on each continuation. Return `{:continue, next, count}`,
`{:done, count}`, `{:retry, code}` or `{:error, code}`. Use safe codes.
Reconcilers must tolerate repetition and guard local writes with
`GoodBase.DataMigration.Context.with_claim/2`. Keep network calls outside
transactions. External work needs `mode: :external` with `delivery: :lookup` or
`delivery: :idempotent` in `use GoodBase.DataMigration`, keyed by the same
durable effect ID. Implement `prepare_effect/2` returning `{:ready, stable_key}`
or `:done`, and `send_effect/2` and `lookup_effect/2` returning
`{:confirmed, next_cursor, count}`, `:not_sent`, `{:retry, code}` or
`{:park, code}`. Also implement `confirmed_checkpoint(run, effect_id)` to
derive `{:continue, next_cursor, count}` locally when an administrator confirms
delivery from provider evidence. This callback runs inside the resolution
transaction. A lost response can leave an uncertain delivery.
Check provider evidence before resolving it. Never retry by issuing a new ID.

## Operations

Open **Admin → Data migrations** at `/admin/data-migrations`. Inspect phase,
progress, attempts and blockers. Pause before maintenance, wait for current
transactions to finish, correct the cause and use the offered resume or retry
action. Refresh stale revisions. Review the actual inputs before approving.
Approvals expire after one hour. Revoke and review again when inputs change.
For spending, follow the [financial procedure](../features/spending.md#category-backfill).
Use authenticated admin actions for effect resolution and retirement. Keep
the reviewed evidence separately. The ledger retains its digest.

PgFlow jobs attempt one batch. The ledger controls retry times and lease
recovery. With no selected consumers, work remains pending even after a
successful required phase. Enable the migration job on a worker and check
its [recurring schedule](workloads.md#recurring-schedules). With
`cron_backend: :disabled`, each selected worker sweeps on its own timer. Inspect `bin/data-migrations status` and the dashboard
until background counts clear. Cleanup remains gated by approval.
