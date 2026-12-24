# Data migrations

From `app/`, run `mix goodbase.gen.data_migration backfill_contact_names --app my_app`.
Implement the generated batch and test in your downstream app. Add the printed
registration to `config/user_app.exs` and keep the bundled entries. Build the
release and inspect `bin/data-migrations plan` before [deployment](deployment.md).
An admitted plugin can supply definitions through its `:data_migration`
registration when the host explicitly admits that capability. Keep the plugin
package installed until all unfinished versions complete or undergo audited
retirement.

## Choosing a contract

Use `:pre_deploy` for bounded work compatible with the old fleet, `:post_deploy`
for required work after fleet replacement, `:background` for incremental work,
and `:cleanup` for explicitly approved removals. Prefer schema expansion,
backfill, verification, and a later cleanup release. Declare prerequisites in
`dependencies` as `{owner, version}` tuples. A failed prerequisite blocks its
dependents. Use `:once` for immutable backfills, `:per_release` for drift repair,
and `:on_change` for desired-state revisions. Register `:on_change` migrations in
host `:extra_data_migrations` as a 3-tuple `{owner, module, desired_state}`;
plugin `:data_migration` registrations do not support desired state. Use
`trigger: :manual` for reviewed work. Put migration and plugin registrations in
compile-time `config/user_app.exs`. Offline `bin/data-migrations plan` sets `GOODBASE_OFFLINE_PLAN=1`, which still
evaluates `config/user_app.runtime.exs` so host drain and shutdown budgets match
live boots. Guard any secret fetches in `config/user_app.runtime.exs` with
`System.get_env("GOODBASE_OFFLINE_PLAN") != "1"`.

Keep one definition per file and list helper file paths relative to it in
`helpers`. Goodbase computes checksums from these sources at compile time so
verification works without source files at runtime. Preserve old `:once` and
`:on_change` files and add a new version when changing behavior. On checksum
drift, recover the original artifact and compare the plan against registered
modules. Never rewrite stored checksums or delete ledger rows.

Database batches commit writes, processed count, and a JSON cursor together in
one transaction. Page by a unique stable key, scope every query to the intended
account, and advance the cursor on each continuation. Return
`{:continue, next, count}`, `{:done, count}`, `{:retry, code}`, or
`{:error, code}` using safe atom or string codes. Reconcilers with
`mode: :reconcile` must tolerate repetition and guard local writes with
`GoodBase.DataMigration.Context.with_claim/2`. Keep network calls outside
database transactions. External work requires `mode: :external` with
`delivery: :lookup` or `delivery: :idempotent` in `use GoodBase.DataMigration`,
keyed by the same durable effect ID. Implement `prepare_effect/2` returning
`{:ready, stable_key}` or `:done`, and implement `send_effect/2` and
`lookup_effect/2` returning `{:confirmed, next_cursor, count}`, `:not_sent`,
`{:retry, code}`, or `{:park, code}`. Also implement
`confirmed_checkpoint(run, effect_id)` to derive `{:continue, next_cursor, count}`
locally when an administrator confirms delivery from provider evidence. That
callback runs inside the resolution transaction. A lost response can leave an
uncertain delivery; check provider evidence before resolving it, and never retry
by issuing a new effect ID.

## Operations

Open **Data migrations** under Admin at `/admin/data-migrations`. Inspect each
run's phase, progress, attempts, and blockers. Pause active runs before
maintenance, wait for current transactions to finish, correct the cause, and run
the offered resume or retry action. Refresh stale revisions before acting. Review
the actual inputs before approving a manual or cleanup run. Approvals expire
after one hour; revoke and review again when inputs change. For spending
backfills, follow the [financial procedure](../features/spending.md#category-backfill).
Use authenticated superadmin actions for effect resolution and retirement. Store
the reviewed evidence separately; the ledger retains only its digest.

Each PgFlow job delivery runs one batch, while the ledger controls retry delays
and lease recovery. With no selected consumers, asynchronous work stays pending
even after a required phase succeeds. Enable the `:goodbase` `:pgflow` workload
on a worker and check `GoodBase.DataMigration.Dispatcher` or the
`pgflow:data_migration` cron schedule. When `pg_cron` or that cron job is
unavailable, `GoodBase.DataMigration.Dispatcher` runs a periodic sweep on the
selected worker. Inspect `bin/data-migrations status` and the admin dashboard
until `background_pending` clears. Cleanup runs remain gated by explicit approval.
