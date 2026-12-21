---
name: gb-cdc
description: Configure and troubleshoot Goodbase change data capture (CDC), account-scoped table routes, outbound CDC webhooks, replication lag and replay.
disable-model-invocation: false
---

# Goodbase change capture

Start with `app/umbrella_apps.exs`, environment overrides, `app/user_apps.exs` (CDC is opt-in, so it must be included), product migrations and current user config. Follow the [CDC runbook](../../../app/apps/goodbase_cdc/README.md). When migrating from the archived package, remove its Git dependency and keep a single migration owner. Check app selection, migrations, the `GoodBase.CDC.Plugin` entry under `:extra_plugins`, the `goodbase_cdc` workload and the `enabled` setting separately. Check actual callback names and versions. Keep changes in product migrations, user config and product modules. Preserve other registrations. Do not print runtime secrets or row values.

## Send order deletes to account webhooks

1. Check the exact schema, account UUID, immutable ownership, non-null key and operation. Check the [publication and replica identity requirements](../../../app/apps/goodbase_cdc/docs/cdc/phase-1.md#publication-and-replica-identity) first. An ID-only primary key cannot provide the account on DELETE. Require a non-null unique replica identity containing account and key or FULL. Never look up today's row to infer the old account. Require database-enforced immutability or FULL comparison for updates.
2. Separate database operator provisioning from application configuration. Use one permanent dedicated pgoutput slot and an explicit product-only publication. Verify membership, flags, cluster, database, ownership, active PID, TLS and finite WAL budget. Verify the login itself has REPLICATION and is not a superuser. No historical snapshot is implied.
3. Select the smallest allowlist and a subset per destination, e.g. only `id` on delete. JSON exposes the entire value. Append CDCSource to existing sources. Use synthetic data and a stable suffix. Run Catalog.validate! and fetch every type. Review existing `cdc:*` subscribers before adding types. Keep webhook worker, permissions and navigation intact.
4. In an isolated local database use two accounts with exact, wildcard and disabled endpoints. Commit one delete for A, roll back another and commit for B. Check one receipt per committed batch, one projection per destination, one event per subscribed account and one delivery per matching enabled endpoint. Check no peer identifiers or unselected fields. Test no listeners and later subscription without backfill. Confirm rollback leaves no work.
5. Without webhooks, use only a local product destination and omit webhook settings. Ordinary webhooks work alone with the bridge omitted.

## Diagnose lag or missing work

Start read-only. Follow sanitized stream, LSN, ordinal, destination and event ID from slot progress to receipt, work state, then webhook delivery if installed. Separate reader lag from delivery backlog. Check WAL status, disk and projected exhaustion, reader ownership and errors, old pending and quarantined heads. Check for schema drift and unavailable unchanged TOAST. Equal ordering keys across tables share a queue within a destination and account. An idle table alone says nothing about reader health.

Never automatically drop, advance or recreate a slot. If missing, lost or suspect, fence readers and writes, preserve work, escalate and record a gap. Verify lineage and WAL continuity before resuming. A snapshot misses deletes and intermediate actions. Never synthesize external actions. Require administrator confirmation for discard and gap resolution. Use authorized account replay only after repair. Explain duplicate HTTP effects and receiver deduplication by event ID. Disabling capture retains WAL until the operator retires the slot.
