# Move observability storage

Keep one writable target and epoch per installation. Never copy minutes, replay
unconfirmed batches into another epoch, dual write or combine reports across a
boundary. A switch makes a visible gap. Host operations can continue without
metrics.

## Prepare

Assign one operator and hold an installation-wide change lock outside both
databases until the fleet agrees. Freeze autoscaling, restarts with old secrets,
deploys and maintenance. Inventory every writer, reader and retention worker,
including disconnected nodes. Compare their effective mode, physical database,
target UUID, epoch and contract against an independent deployment record.
`Release.verify()` checks one destination only. Two databases can each pass it.
If nodes disagree, a writer is unaccounted for, or either destination might
still accept traffic, **stop the switch**. Isolate credentials and sessions,
fence both sides and treat the entire overlap as uncertain. Never fall back to
the primary on an outage.

Check clocks, connection budgets, storage capacity, backup age and restore
access. Use the [provisioning instructions](README.md#provision-one-target)
for host migration, roles and signed deployment approval. Two builds may share
one pin if both verify contract 1 and enforce the same fence. Install compatible
additive migrations on the live target first. Leave fenced destinations alone
until the rotation below. Retire incompatible binaries before changing the
contract. Revoke access for clients that bypass the row lock.

## Pause, drain and fence

1. Stop admission to the metrics runtime on every node, including maintenance
   nodes. Disabling collection alone leaves readers and retention running.
   Gracefully stop the runtime with its Repo available. The writer has two seconds
   to flush closed minutes and save the open minute as partial. Check receipts
   and heartbeats, not just process exit. If a deadline expires, stop retries,
   record the earliest unconfirmed minute and keep collection paused.
2. Save a watermark in the change record **outside the backup domain**. Include
   the physical destination, mode, target ID, epoch, contract, build and node
   roster, UTC pause time, last confirmed closed minute per node and any partial
   or missing minutes. A maximum heartbeat alone cannot prove coverage. Keep
   this record current during normal operation and at each backup.
3. As the schema owner, substitute the recorded UUIDs below. Require exactly
   one returned row. On timeout or mismatch, roll back and investigate.

```sql
BEGIN;
SET LOCAL lock_timeout = '2s';
UPDATE goodbase_observability.storage_info SET fenced = true
 WHERE target_id = '<old-id>' AND epoch = '<old-epoch>'
   AND version = 1 AND NOT fenced RETURNING *;
COMMIT;
```

The update waits for existing writer locks. Recheck the watermark after commit.
With the old configuration, `GoodBase.Observability.Release.status()` must
return `:fenced`. A previously verified runtime must reject a write transaction
before its callback runs (`:fenced`, or `:unavailable` after recheck). Confirm
no new receipts. Do not activate another target until the source fence is
confirmed. A network timeout proves nothing about the remote fence.

Before rotating or restoring, block runtime connections to the candidate and
terminate existing runtime sessions. Allow only the deployment operator. For
`shared` or `pool`, where host connections may use the same role, keep those
host processes stopped unless metrics access is independently blocked. Keep
the restriction through migration, gap insertion and verification. Never
publish a restored database at a live endpoint for inspection.

## Switch and resume

For `shared` to `pool`, keep the primary database and target ID. Unset
`OBSERVABILITY_DATABASE_URL`. Allocate a fresh epoch. For any existing fenced
destination, including rollback, change the row and schema comment in one
transaction. Check the destination's own prior pin, not the source pin.

```sql
BEGIN;
SET LOCAL lock_timeout = '2s';
DO $$ BEGIN
  UPDATE goodbase_observability.storage_info
     SET epoch = '<fresh-epoch>', fenced = false
   WHERE target_id = '<id>' AND epoch = '<prior-epoch>' AND fenced AND version = 1;
  IF NOT FOUND THEN RAISE EXCEPTION 'wrong pin or missing fence'; END IF;
  COMMENT ON SCHEMA goodbase_observability IS 'goodbase_observability:<id>:<fresh-epoch>';
END $$;
COMMIT;
```

For `pool` to `database`, repeat the pause and fence. Provision an empty
metrics-only database with a new target ID and fresh epoch. Set the secret URL
only for `database`. Keep the primary metrics schema fenced.

Set `OBSERVABILITY_STORAGE`, `OBSERVABILITY_TARGET_ID` and `OBSERVABILITY_EPOCH`
on the deployment job and all paused runtimes. After provisioning or rotating
the row and comment, run `bin/goodbase eval 'GoodBase.Observability.Release.migrate()'`
with the migration role and current host migration authorization (same signed
intent for coordinated deployments). This includes rollback and approved
restores: a trusted fenced predecessor can be behind on additive migrations.
The fence masks layout status and prevents migration until rotation. Proceed
only on success. On failure keep access blocked, re-fence the candidate and
investigate. Never force an incompatible schema or unknown pin.

Record a half-open UTC interval on the destination, from the first uncertain minute
through the planned restart minute, rounded outward to whole minutes. Extend
it if restart slips or the fleet is incomplete. Use `restore` for recovery.

```sql
INSERT INTO goodbase_observability.invalidations
  (epoch, collector_id, start_minute, end_minute, reason)
VALUES ('<fresh-epoch>', '00000000-0000-0000-0000-000000000000',
        '<start-utc>', '<exclusive-end-utc>', 'cutover');
```

Run `bin/goodbase eval 'GoodBase.Observability.Release.verify()'`. Admit only
one canary with collection enabled and **`GOODBASE_WORKLOADS=none`** set
before boot. The metrics runtime starts independently of workload selection.
The default `all`, `goodbase_observability` and `goodbase_observability:retention`
all select retention. On the running canary (not a separate `eval` VM), check:

```elixir
false = GoodBase.Workloads.enabled?(:goodbase_observability, :retention)
%{status: :ready} = GoodBase.Observability.Storage.health()
nil = Process.whereis(GoodBase.Observability.Retention)
```

Wait for a closed heartbeat after its partial startup minute.
From an authenticated current superadmin scope run
`GoodBase.Observability.summary(scope, start: start, end: stop, builds: [build])`
outside a host transaction. Check the new heartbeat and a partial boundary
point. On a reused destination, query the old drain minute with the same build
that recorded an attempt and heartbeat there. Require zero attempts and zero
heartbeats in the new epoch. Do not claim complete coverage for the fleet
based on one canary. If verification or the
report fails, stay paused and fence the candidate before rollback. Otherwise
resume the remaining nodes and boot the designated maintenance node with
`goodbase_observability:retention` in `GOODBASE_WORKLOADS`. Check the independent
roster, writer health and retention checkpoint. Save the new watermark and
release the change lock.

## Rollback, restore and cleanup

Rollback is another switch. Drain and fence the current destination, verify
the old destination is still fenced, and rotate it to a **new** epoch. Repeat
the authorized migration, gap, verification, canary and resume checks.
Do not undo schema migrations or restore
the old configuration verbatim.

Restore a backup offline with runtime access blocked. Compare its identity,
epoch, fence, receipts and per-node progress with the external record. A
backup can resurrect an unfenced epoch even if its UUIDs match. Quarantine any
mismatch or regression, even if `Release.status()` returns `:ready` and the
fleet maximum heartbeat matches. A fence alone does not clear a regression.
Do not repoint the fleet to satisfy verification.
Fence the restored row in isolation, establish provenance, obtain recovery
approval and fence the live source. Repeat the isolated rotation to a fresh
epoch and authorized migration above. Mark `restore` from the earliest minute
whose completeness cannot be proved through recovery, including the interval
lost after the backup. If
there is no reliable lower bound, invalidate the entire retained window.
Repeat the canary checks inside and beyond that span.

Keep retired history read-only for authorized investigation by explicit epoch.
Never unfence it for reporting. Active-schema retention expires old epochs too.
A fenced database cannot run that worker. Assign an owner and expiry date at
cutover. After the seven-day history window and any required hold, have the
owner verify the active pin again and remove expired isolated history under
the approved disposal policy. Expire backups and revoke obsolete credentials.
Never drop a shared schema to clean up one epoch.
