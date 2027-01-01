# PostgreSQL roles for observability

Use a deployment role to own the pinned schema, run [migrations](README.md)
and manage the fence and epoch during [cutover](CUTOVER.md). Keep that role
off serving nodes. Runtime logins need `CONNECT` to the chosen database.
They need no ownership, schema creation, migration ledger writes or permission
to change the pin. Check inherited privileges, including grants to `PUBLIC`.

After migration, grant the following privileges to existing non-owner roles
in the metrics database. Substitute your role names. In `shared` and `pool`
mode apply these grants in the host database to the host login. In `database`
mode the metrics login needs no access to `public`. The host still checks
superadmin status through `GoodBase.Repo` before reading reports.

## Verification and reports

```sql
GRANT USAGE ON SCHEMA goodbase_observability TO obs_report, obs_write, obs_cleanup;
GRANT SELECT ON goodbase_observability.storage_info,
  goodbase_observability.schema_migrations, goodbase_observability.capacity,
  goodbase_observability.minutes, goodbase_observability.collectors,
  goodbase_observability.invalidations TO obs_report, obs_write, obs_cleanup;
```

These grants allow schema verification and historical reports. A strictly
read-only reporter gets `:unavailable` for the separate retention health
check. To include that checkpoint, give the reporter the two grants below
as well. A node that only verifies the schema can omit the three history
tables in the last two lines above.

## Fence lock and retention health

```sql
GRANT SELECT ON goodbase_observability.receipts TO obs_write, obs_cleanup;
GRANT UPDATE (singleton) ON goodbase_observability.storage_info TO obs_write, obs_cleanup;
```

Both writes and retention use `FOR SHARE NOWAIT` to hold the pin against a
concurrent fence. PostgreSQL requires update access to at least one column.
The check constraint fixes `singleton` at true. Never grant runtime roles
table-wide `UPDATE` on `storage_info`.

## Writer

```sql
GRANT INSERT ON goodbase_observability.minutes, goodbase_observability.collectors,
  goodbase_observability.invalidations, goodbase_observability.receipts TO obs_write;
GRANT UPDATE (updated_at) ON goodbase_observability.collectors TO obs_write;
GRANT UPDATE (minute_rows, live_bytes) ON goodbase_observability.capacity TO obs_write;
```

## Retention worker

```sql
GRANT DELETE ON goodbase_observability.minutes, goodbase_observability.collectors,
  goodbase_observability.invalidations, goodbase_observability.receipts TO obs_cleanup;
GRANT UPDATE (minute_rows, live_bytes, last_cleanup_at)
  ON goodbase_observability.capacity TO obs_cleanup;
```

Accounting triggers update `live_bytes` as the caller. A node running both
collection and `goodbase_observability:retention` needs both sets of grants
on the same login. Turning collection off does not stop scheduled cleanup.
Check that `last_cleanup_at` advances. A successful `verify` alone does not
test the lock, deletes or accounting updates.

[roles_test.exs](test/roles_test.exs) applies these exact statements to random
`NOLOGIN` roles, revokes `PUBLIC`'s use of `public` in its own metrics database,
writes and retries a batch, reads its heartbeat as a reporter, ages the records
and runs `Retention.cleanup/0` as the cleanup role. It checks that all four
records disappear and both capacity counters return to zero.
