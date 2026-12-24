# Account hook delivery

`GoodBase.Hooks.DeliveryAdapter` implements the `GoodBase.Hooks.Delivery` port. Register it alongside your sources, providers, and activation port in host configuration.

```elixir
config :goodbase, GoodBase.Hooks,
  activation: {GoodBase.Plugins.Activation, nil},
  delivery: {GoodBase.Hooks.DeliveryAdapter,
    authorize: &MyApp.Observation.allowed?/3,
    with_effect: &GoodBase.Plugins.Activation.with_local_effect/3}
```

The host supplies the observation authorization function for account subscriptions. At boot, Goodbase compiles the admitted event catalog into exact Jido routes. Restart each node after changing registrations.

Run migrations before starting workers. Verify that the database contains the `hooks_deliver` job and same-name step with 8 max attempts, a 30-second base delay, and a 60-second timeout. Roll out compatible readers everywhere before enabling emitters. Both PgFlow configurations, `:pgflow` and `GoodBase.PgFlow`, must use `GoodBase.Repo`.

## Emitting

Authorize the operation and acquire account and shared configuration locks before writing domain rows. Call `GoodBase.Hooks.emit(context, key, projection)` on the writer process inside the outer managed transaction. Propagate staging errors from `Repo.transact/2`, call `Repo.rollback/1` on error inside `Repo.transaction/2`, and return `{:ok, :staged}` on success inside an `Ecto.Multi.run/3` step. Returning an error tuple alone inside `Repo.transaction/2` commits the write.

The event input schema defines the full public projection, so include only small, immutable facts. Each encoded durable job input is limited to 64 KiB. The host supplies account and correlation IDs separately. Each emit generates a new event ID and carries no principal or causation field. Deduplicate domain commands before emitting. Rule grants must be opaque references that resolve under current policy. Never place scopes, secrets, or permission snapshots into projections or grants.

## Live lifecycle

When `GoodBase.Hooks.DeliveryAdapter` is configured, the plugin supervisor starts `GoodBase.Hooks.Live` after PubSub. The reconciler starts approved plugin consumers on each node, keyed by binding generation and handler ID. Disabling a plugin or rotating its generation retires the old consumer. For host observers, supervise `Live.consumer(Hooks.runtime(), account_id, key, target)` for each required account using a pinned host target. Interactive subscriptions do not need permanent children.

`Live.subscribe(scope, key)` returns `{:ok, monitor_ref}`. A trusted plugin adapter can call `Live.subscribe(runtime, scope, key, target)` with its admitted live target. The configured `authorize` function receives `scope`, `key`, and `target`, where `target` is `nil` for an account observer. It must read current account and principal access, then return `true` to authorize, `false` to deny, or an error tuple for a temporary failure. Access defaults to denied. Temporary policy or infrastructure failures return `{:error, :unavailable}`. Changing credentials replaces the old subscription, even when the new scope is denied. Retrying with the same credentials reuses a healthy reference. Subscription processes also recheck any captured plugin binding.

Handle `{:goodbase_signal, ref, signal, metadata}` messages only when `ref` matches your current monitor reference. Call `Live.unsubscribe(ref)` from the owning process when done. On a `:DOWN` message, reauthorize, resubscribe, and refetch current domain state. Live messages can be lost, delayed, or duplicated. Permanent callbacks run serially per child process with a 5-second timeout. Because each node can run the same live callback, use durable delivery for shared side effects.

## Execution and operations

The `with_effect` gate receives the event, the pinned target, and a zero-argument dispatch function. Boot requires a three-argument `with_effect` gate whenever the catalog contains plugin event handlers or rule event actions. Host-only delivery can omit it. When `rule_providers` or `rules` is configured, `GoodBase.Hooks.RuleEngine.Boot` automatically installs `GoodBase.Hooks.RuleEngine.Delivery.with_effect/3` or composes it with an existing `:with_effect` gate.

The built-in `GoodBase.Plugins.Activation.with_local_effect/3` rechecks the pinned plugin binding and holds its lock through dispatch. It passes host targets through and rejects rule targets. Supply a custom host gate if you run external effects or bypass the rule engine boot wiring. Check all captured generations and rule authority under the shared locks. For local effects, run the dispatch function inside the transaction and roll back on callback errors. For external calls, commit the start check first and run the call inline outside the transaction. A deferred effect requires another authority check before it runs.

Inside a durable observer, `GoodBase.Hooks.DeliverJob.execution/0` returns a map with `event_id`, `effect_key`, `run_id`, and `attempt`. Store a unique business key and `effect_key` alongside local mutations, or pass `effect_key` to an idempotent remote provider. An observer returns `:ok`, `{:error, :duplicate}`, or `{:error, {:reject, code}}` where `code` is `:invalid`, `:forbidden`, or `:retired`. Any other error triggers a retry. A missing plugin registration with an active binding retries during rollout, while a stale generation skips cleanly. Keep compatible definitions deployed until all queued runs drain.

Monitor `[:goodbase, :hooks, event]` telemetry for `:stage`, `:committed`, `:publish`, `:observe`, and `:attempt`. `:stage` reports provisional staging before commit, so separate transport acceptance from actual receipt. Alert on rejections, overload, and pending run age. Join PgFlow run failures by flow slug and run ID to detect exhausted retries. Core job telemetry can report a successful enqueue before an enclosing transaction rolls back. Restrict database access to the queue and archive tables. The daily `pgflow_prune` job deletes finished `hooks_deliver` runs after seven days. To prune by hand, run:

```sql
SELECT pgflow.prune_data_older_than(interval '7 days', ARRAY['hooks_deliver']);
```

Stop emitters and drain pending runs before rolling back migrations. There is no replay API.

## Verification

Run `app/scripts/hooks_isolated.sh` from the repository root to execute the concurrent seat limit test in `apps/goodbase/test/goodbase/hook_adoption/accounts_test.exs` and the two-node delivery test in `apps/goodbase/test/goodbase/hooks/cluster_test.exs`, which the normal test suite omits. The script runs with `GOODBASE_APPS=goodbase,goodbase_web` and requires fetched Mix dependencies, local PostgreSQL with the test credentials, and the ability to start a BEAM peer node. It creates, migrates, and drops a separate UTC database for each test. The two-node test waits for a real worker timeout and takes about a minute.

For manual runs from `app/`, set a branch-specific `BRANCH_DB` and use a UTC test database. The distributed test requires a separate, empty disposable database named `goodbase_${BRANCH_DB}_test_hooks_peer`. It commits real rows and starts workers, so drop that disposable database after the run.

```sh
mix test apps/goodbase/test/goodbase/hooks apps/goodbase/test/goodbase/pgflow/telemetry_test.exs
MIX_TEST_PARTITION=_hooks_peer elixir --sname hooks_origin -S mix test apps/goodbase/test/goodbase/hooks/cluster_test.exs
```

The distributed fixture advances the visibility deadline of each requeued test task to avoid waiting through exponential backoff, while still exercising the actual worker timeout.
