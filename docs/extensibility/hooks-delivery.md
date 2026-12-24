# Account hook delivery

The core transport implements the Phase 1 delivery port. Register it alongside sources,
providers, admission and activation in the host configuration.

```elixir
config :goodbase, GoodBase.Hooks,
  activation: {GoodBase.Plugins.Activation, nil},
  delivery: {GoodBase.Hooks.DeliveryAdapter,
    authorize: &MyApp.Observation.allowed?/3,
    with_effect: &GoodBase.Plugins.Activation.with_local_effect/3}
```

The host supplies the observation policy for account subscriptions. Boot compiles the admitted event
catalog into exact Jido routes. Restart each node after changing registrations.
Migrate before starting workers. Check that the database has the
`hooks_deliver` job and same-name step with 8 attempts, 30 seconds base delay
and 60 seconds timeout. Roll compatible readers out everywhere before enabling
emitters. Both PgFlow configurations must use GoodBase.Repo.

## Emitting

Authorize the operation and acquire account and shared configuration locks before
writing domain rows. Call `GoodBase.Hooks.emit(context, key, projection)` on the
writer process inside the outer managed transaction. Propagate staging errors from
`Repo.transact`, call `Repo.rollback` on error inside `Repo.transaction`, and
convert success to `{:ok, :staged}` in a Multi.run step. A returned error tuple
alone in Repo.transaction commits the write.

The entire event input schema is the public projection. Declare only small,
immutable facts. Each encoded durable input is limited to 64 KiB. The host
supplies account and correlation separately. Phase 1 generates a new occurrence
per emit and has no principal or causation field. Deduplicate domain commands
before emit. Rule grants must be opaque references resolvable under current policy.
Never put scopes, secrets or permission snapshots into projections or grants.

## Live lifecycle

With this delivery adapter configured, the plugin supervisor starts
`GoodBase.Hooks.Live` after PubSub. The reconciler starts approved plugin
consumers on each node, keyed by binding generation and handler. Disable or
rotation retires the old consumer. For host observers, supervise
`Live.consumer(Hooks.runtime(), account_id, key, target)` for each required
account, with a pinned host target. A subscription needs no permanent child.

`Live.subscribe(scope, key)` returns `{:ok, monitor_ref}`. The trusted plugin
adapter can use `Live.subscribe(runtime, scope, key, target)` with its admitted
live target. The configured authorization function receives scope, key and target
(nil for an account observer). It must read current account and principal access.
Return true to authorize, false to revoke or an error tuple for temporary failure.
Access defaults to denied. Temporary policy and infrastructure failures return
`{:error, :unavailable}`. A change of credentials replaces the old subscription,
even if access is denied under the new scope. A retry with the same credentials
reuses a healthy reference. Subscription processes additionally recheck the binding.

Handle `{:goodbase_signal, ref, signal, metadata}` only for the current reference.
Call `Live.unsubscribe(ref)` from the owner. On DOWN, reauthorize, resubscribe
and refetch current domain state. Live messages can be lost, delayed or duplicated.
Permanent callbacks run serially per child with a five-second limit. Each node
can perform the same live effect. Use durable delivery for shared effects.

## Execution and operations

The host fence receives the event, pinned target and zero-argument dispatch
function. Admission requires a three-argument fence when the catalog includes
plugin event handlers or rule event actions. Host-only delivery can omit it.
The built-in `Activation.with_local_effect/3` rechecks the pinned plugin
binding and holds its lock through dispatch. It passes host targets through
and rejects rules. Supply a host gate for rules or external effects.
Check all captured generations and rule authority under the shared locks. For
local effects invoke dispatch in the transaction and roll back callback errors.
For external calls commit the start check and invoke inline outside the transaction.
A deferred effect requires another check.

Within an observer, `GoodBase.Hooks.DeliverJob.execution/0` exposes the occurrence,
run ID, attempt and stable effect key. Keep a unique business key and effect key
with local mutations or pass the key to an idempotent remote provider. The Phase 1
observer returns `:ok`, `{:error, :duplicate}` or
`{:error, {:reject, code}}` for invalid, forbidden or retired effects (atom codes).
Other failures retry. A missing plugin registration with an active binding retries
during rollout. A stale generation skips. Retain compatible definitions until drained.

Track `[:goodbase, :hooks, event]` for stage (provisional), committed, publish,
observe and attempt. Distinguish transport acceptance from receipt. Alert on
rejections, overload and pending age. Join PgFlow run failures by slug and run ID
for exhaustion. Core jobs telemetry can report a successful enqueue before rollback.
Restrict queue and archive access. The daily `pgflow_prune` job deletes finished
`hooks_deliver` runs after seven days. To prune by hand, run:

```sql
SELECT pgflow.prune_data_older_than(interval '7 days', ARRAY['hooks_deliver']);
```

Stop emitters and drain pending runs before rollback. There is no replay API.

## Verification

Run `app/scripts/hooks_isolated.sh` from the repository root to exercise the
concurrent seat limit, Routines retry and two-node delivery tests that the
normal suite omits. This requires the Routines app, fetched Mix dependencies,
local PostgreSQL with the test credentials and the ability to start a BEAM
peer. The runner creates, migrates and drops a separate UTC database per test.
The two-node test waits for a real worker timeout and takes about a minute.

For manual runs from `app/`, use a branch-specific BRANCH_DB and a UTC test database. The
distributed test requires a separate, empty disposable database named
`goodbase_${BRANCH_DB}_test_hooks_peer`. It commits real rows and starts
workers. Drop that disposable database after the run.

```sh
mix test apps/goodbase/test/goodbase/hooks apps/goodbase/test/goodbase/pgflow/telemetry_test.exs
MIX_TEST_PARTITION=_hooks_peer elixir --sname hooks_origin -S mix test apps/goodbase/test/goodbase/hooks/cluster_test.exs
```

The distributed fixture advances the visibility deadline of each requeued test
task to avoid waiting for exponential backoff. It uses the actual worker timeout.
