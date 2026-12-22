# Plugin activation

For [coordinated deployments](deployment.md), the runner executes signed postdeploy after fleet convergence. Use resume for recovery. Direct sync instructions below apply only to standalone hosts. Explicitly admit plugin [data migrations](data-migrations.md) and retain their implementations until completed or retired.


Run the umbrella migrations before enabling plugins. The core supervisor starts a local cache, registry, dynamic supervisor and reconciler after PubSub. No optional application or Horde membership is required. An empty installation starts no plugin workers.

## Activation modes

Each admission record requires `activation`. Setting `:installation` applies
host configuration to existing and future accounts. Set `activation: :managed`
for explicit host assignments or `activation: :account` for self-service.
Replace any earlier native `mode` key explicitly before upgrading. Admission fails if the key is missing.

Account-scoped operations always use a current account binding. For an
installation, that binding is a projection of the host generation. Sync
retires incompatible approvals when authority changes. Native installation
entries appear read-only with `host_managed: true` and no account revision or
generation exposed. Managed assignments and receiver-only installation
entries stay outside account management.

### Legacy migration collision

If an old webhook installation recorded migration `20261220100000`, check for a WebRTC version collision before upgrading. Back up the database and reconcile the migration history with your deployed schema before running migrations.

For a native operation call `GoodBase.Plugins.Access.authorize(scope, row, permission)`.
Keep the returned reference and check `Access.current?(ref)` before delayed work.
A new binding generation cannot revive an old reference. Recheck under the
permission transaction for writes. Discovery alone grants no later authority.

## Host configuration

Configure [admission](../app/docs/plugins.md) and both runtime ports in the host.

```elixir
config :goodbase, GoodBase.Hooks,
  activation: {GoodBase.Plugins.Activation, nil},
  delivery: {GoodBase.Hooks.DeliveryAdapter,
             with_effect: &GoodBase.Plugins.Activation.with_local_effect/3}
```

The default `GoodBase.Plugins.Installed` catalog uses admitted handlers and defaults to empty settings at version 1. It checks the installed application version and schema. The account context checks account status and verifies that all required providers are active and compatible in the same account. Enable providers first and disable dependents first. Each node reconciles live plugin consumers automatically with this transport.

The default catalog accepts workers, [rule choices](../app/docs/hook-rules.md) and plugin surfaces. It reserves overrides against enabled rules automatically. Use a custom catalog for host-specific schemas beyond the native scalar fields. Supply only the additional adapters the host needs.

```elixir
config :goodbase, GoodBase.Plugins.Activation,
  catalog: MyHost.AdmittedPlugins,
  secrets: MyHost.Versions,
  rules: MyHost.RuleReservations
```

Implement `GoodBase.Plugins.ActivationCatalog` against the same immutable installation used for hook admission. The local `ready?(account_id, plugin_id)` check must include application, schema and account eligibility. Keep it safe to call inside a transaction. The `entries/0` map is keyed by plugin ID. Each normalized entry has this shape.

```elixir
%{
  contract_id: contract_hash,
  settings_version: 1,
  capabilities: ["notify", "sync"],
  dependencies: %{"sync" => ["notify"]},
  settings: %{"batch" => %{type: :integer, min: 1, max: 50, default: 10}},
  secret_slots: %{"credential" => true},
  grants: %{"sync" => ["credential"]},
  overrides: %{},
  workers: %{"sync" => %{callback: MyHost.Sync, interval: 60_000, timeout: 5_000}},
  live: ["notify"]
}
```

Use unique capability IDs. Handler IDs and worker keys are capability IDs. Map each override ID to its resolve key. Use the deterministic compatibility hash from admission. Drain incompatible nodes before reconfiguring. A missing or incompatible package blocks execution while retaining desired state. Disable remains available for cleanup. Configuration without overrides can proceed while another binding is blocked. A new override requires enough compatible metadata to rule out conflicting reservations.

During a rolling deployment, keep handler declarations installed on every node until the affected bindings have been disabled or migrated. When the activation port runs, it rejects an unknown enabled owner even if another plugin still serves the key. Phase 1 skips activation entirely when there are no plugin candidates. Drain incompatible nodes before removing the last candidate for a guard.

## Deployment and host control

Keep both hooks ports above for all three modes.

For standalone releases run `mix goodbase.plugins.check` in the build and compare its fingerprint with
`bin/goodbase eval 'GoodBase.Release.check_plugins!()'`. Run migrations before rollout.
Once all nodes use the new release, run
`bin/goodbase eval 'GoodBase.Release.sync_plugins!()'` before enabling new traffic.
For a Mix deployment, run `mix run -e 'IO.inspect(GoodBase.Plugins.Host.sync())'`
at the same stage. Follow the same sequence after a rollback.
Retry sync if the installation lock is busy. Repair logs account conflicts,
continues with other accounts and retries on subsequent reconciliation passes.
A `:blocked` result means initial validation failed. An `:interrupted` result
retires an active generation but preserves the last approved configuration.
Resolve missing settings or provider readiness before continuing.
Run sync again to verify unchanged generations. Build checks and intake never
provision bindings.

An installation initially enables available capabilities with validated
defaults. Configure `host_configuration: Shop.PluginDefaults` under
`GoodBase.Plugins` to supply `configuration(plugin_id)` returning `:default`
or a complete document like the one below. Use immutable secret references.
The secret provider receives `:installation` for global credentials and the
target account ID for account or managed credentials. Sync preserves explicit
disables. Only deployment code should invoke it.

```elixir
alias GoodBase.Plugins.Host
id = "acme.events"
entry = GoodBase.Plugins.catalog().activation[id]
attrs = %{contract_id: entry.contract_id, settings_version: entry.settings_version,
          capabilities: ["receive_events"], settings: %{}, secret_refs: %{}}

# Installation commands use the current revision from Host.installation(id).
{:ok, saved} = Host.configure(admin_scope, id, attrs, Host.installation(id).revision)
{:ok, off} = Host.disable(admin_scope, id, saved.revision)
{:ok, _} = Host.enable(admin_scope, id, attrs, off.revision)

# For a managed admission, use the assignment revision, initially zero.
{:ok, assigned} = Host.assign(admin_scope, account_id, id, attrs, 0)
{:ok, updated} = Host.update(admin_scope, account_id, id, attrs, assigned.revision)
{:ok, _} = Host.revoke(admin_scope, account_id, id, updated.revision)
```

These trusted Elixir commands require an authenticated superadmin. No public
host write routes exist. Installation state is authoritative while projections
are repaired. A stale projection cannot authorize work. After a mode change,
sync before serving traffic and approve any required fresh assignments.
To stop rollout, pause intake, disable dependents before providers, then check
queued attempts for retired generations. Retain endpoint secrets and inbox
history for investigation. A compatible reactivation accepts new events only.

## Account management

Only admissions with `activation: :account` are editable here. Use a current human membership scope. Inventory requires `plugins:view`. Mutations require `plugins:manage`. The account allowlist caps both. The host surface must verify the session or human OAuth grant independently.

Read `Activation.get(scope, plugin_id)` or `Activation.list(scope)`. Supply the observed revision to `enable/4`, `configure/4` or `disable/3`. Missing bindings start at zero. Submit complete documents with atom keys for contract_id, settings_version, capabilities, settings and secret_refs. Settings use string keys and declared integers, booleans, strings or nested objects with fields. Fields are required unless marked optional or defaulted. Every effective enabled change retires the prior generation. Disable retains configuration. Audit sink failure aborts the transaction. Configure a durable audit sink if retention is required.

Each secret slot maps to a required flag. Specify `:keep`, `:clear` or `{:replace, immutable_version}` per slot. The host provider implements `fetch(target, plugin_id, slot, version, mode)`. Verify ownership and availability in both modes. Return `{:ok, :verified}` for `:verify` and `{:ok, value}` for `:resolve`. Any other result blocks use. Save secret selections outside ambient transactions so preflight can run before locking. Keep provider credentials and revocation checks inside scoped adapters. Never log or persist the effect invocation.

Native `:settings` options contain a positive `version` and a string-keyed
`fields` map. Each field declares a string, integer or boolean type. Optional
keys include `required`, `default`, `min` and `max`. Bounds apply to integer
values or string length. On a version upgrade the host retains matching
settings, applies submitted changes and validates the result. A `:secret_slots`
registration maps each slot to the local capability IDs that may use it.
The secrets provider can implement `choices(account_id, plugin_id, slot)`
returning `{:ok, [{safe_label, immutable_version}]}`. Expose only labels and
opaque versions. Unavailable choices prevent editing. On a stale revision,
reload the current state before resubmitting. A `:services` declaration must
match host grants. The opt-in `GoodBase.Plugins.HostServices` adapter offers
`account.time_zone` to authorized actions and event consumers.

## Checking disable impact

The account plugin detail page shows binding health, worker leases and
affected rules. With `inbound_webhooks:view`, the disable confirmation also
shows affected receiver and pending event counts when there is an impact. Review the revision and impact before disabling a plugin.
Re-enabling creates a fresh generation. Disable and re-enable any suspended
rules to bind them to that generation.

Run migration `20261219093400` for delivery counters. The counters describe
attempts for the current revision and can miss updates when storage is
unavailable. Use business receipts for deduplication. Hook deliveries have no replay.
Inbound webhook replay requires the original active generation.
`GoodBase.Plugins.Diagnostics.fetch/2` rechecks access and the binding
after collecting these observations.

## Native runtime ownership

Register a supervisor implementing `child_spec(context)`. A `:node` child runs
on each node. A `:cluster` child runs under a shared lease keyed by plugin and
runtime. Apply migration `20261224110000` first. Both scopes receive a plugin
ID and key, with no account authority. Supply a fresh access reference to
`context.execute.(ref, fun)`, `context.write.(ref, fun)` or
`context.effect.(ref, fun)`. Execution admits preparation only. Guard every
write and effect separately. Return a tagged result from transactional writes.

An `:account` child uses a binding lease and receives account ID, generation,
fence and unary write and effect gates. A takeover increments the fence.
The old owner's writes fail even if the process survives. External effects
already sent cannot be recalled. Use idempotency keys or enforce the fence
at the destination.

A `:workload` registration names an atom ID and PgFlow job module. Select it
with `GOODBASE_WORKLOADS=otp_app:workload`. Producers can enqueue without
running consumers. Use `perform do &__MODULE__.execute_authorized/2 end` and
resolve the original account and actor at execution. Recheck the current grant
and the captured generation for account-mode work.

## Vault namespaces

A plugin that stores secrets declares its vault namespaces with a
`:vault_namespace` registration. It is infrastructure, so `capability` is
`nil` and `owns` is false. `options` holds only `module`, which implements
`GoodBase.Vault.Source`. Add `:vault_namespace` to the admission record's
`allowed_kinds`.

```elixir
def registrations do
  [%{kind: :vault_namespace, key: "secrets", capability: nil,
     options: %{module: Acme.Events.VaultNamespaces}}]
end
```

```elixir
defmodule Acme.Events.VaultNamespaces do
  @behaviour GoodBase.Vault.Source

  @impl true
  def namespaces do
    [[id: "acme.events.credentials",
      reencrypt: [{Acme.Events.Connection, [:credentials]}]]]
  end
end
```

Every namespace ID must start with the plugin ID and a dot, here
`"acme.events."`. The vault reads these registrations at boot and stops boot on
an invalid declaration. Store values with `GoodBase.Vault.Encrypted.Binary` or
`GoodBase.Vault.Encrypted.Map`. The namespace uses
`GOODBASE_VAULT_KEY_ACME__EVENTS__CREDENTIALS` when it is set, and otherwise a
key derived from `GOODBASE_VAULT_KEY`. With `key: :dedicated` it needs its own
variable. See [Platform extensions](../app/docs/extensibility-platform.md#encryption-at-rest)
for the other declaration keys and custom key sources. Namespaces do not
isolate plugins from each other, because any code in the release can decrypt
any namespace.

## Consumers and recovery

Authorize the domain operation first. For a local write, hold the shared installation lock before account access, then validate the account binding before locking domain rows. Use `Activation.resolve(target, plugin_id, capability_id)` for a new receiver and `Activation.check(ref, capability_id)` to revalidate a captured reference in the write transaction. The target is `:installation` or `{:account, account_id}`. Handle errors by rolling back. Rule writers call `Activation.reservations(account_id)` under the account lock before editing reservations. The configured rules module implements `conflict?(account_id, keys)` in that same transaction.

Capture the exact binding at emit. Each external attempt calls `Activation.with_effect(context, binding, capability, fun)` outside a transaction. An optional fifth argument checks caller authority under the final locks and returns `:ok` or an error. Commit admits one immediate call. Disable can complete while that call finishes. Treat stale work as terminal and retry temporary unavailability with bounds. Pass an idempotency key to remote systems.

Scheduled callbacks implement `tick(key, context, services)`. Times are milliseconds. Use `services.write.(fn -> {:ok, result} end)` for local transactions and `services.effect.(fn invocation -> ... end)` for external calls. Return `:ok` or a tagged error. Keep work inside the tick. The context carries the fence for downstream systems. A 30-second database lease renews every ten seconds independently of the tick. PostgreSQL computes expiry in UTC. Local writes hold a key-share lock so renewal can update the deadline while takeover requires an exclusive row lock. Claim attempts skip locked leases and use a 150 ms transaction-local lock timeout for other contention. The reconciler retries unsuccessful starts. The first tick runs immediately on acquisition, including after takeover. The interval applies from completion to the next tick on that owner. A live adapter accepts `{binding, key, via_name}` as its temporary child argument and registers under that name on every node. Delivery remains responsible for checking each invocation.

Use `GoodBase.Plugins.Reconciler.status/0` and `repair/0` from a trusted host console. Repair scans active accounts in pages and rechecks missing children. Hints accelerate the periodic sweep. Monitor `[:goodbase, :plugins, event]` for `:sweep`, `:stale`, `:worker_failure` and `:notification_failure`. A healthy worker process alone conveys no authority.

The [package tests](../app/apps/goodbase/test/goodbase/plugins/package_test.exs) exercise admission, account activation, the invitation pilot and both transports together. Rule reservations and credential providers use host adapters.

## Replacement and removal

Before replacing or rolling back a release, observe every serving node
with `bin/data-migrations shutdown` and the pinned target with the offline
budget command. The standalone Fly and SSH adapters perform this check on
resume too. A failed inventory cannot establish a first install. Supply
measured `GOODBASE_PROVIDER_DEADLINE_MS` and `GOODBASE_HOST_SHUTDOWN_MS`.
Reserve host time plus the sum of each runtime's child timeout and 1,500 ms
of owner overhead, including owners that are no longer selected. A child
defaults to 5,000 ms. Larger requests need a `lifecycle_limits` entry
under `GoodBase.Plugins` keyed by `{plugin_id, key}`.

The [WebRTC package](https://github.com/agoodway/goodbase-plugin-webrtc/blob/main/test/fixtures/package/README.md)
reserves 305,000 ms for its 300,000 ms drain, 5,000 ms each for NodeMonitor
and SessionSupervisor and 1,500 ms for its owner. The total of 316,500 ms
exceeds Fly's 300,000 ms ceiling even before host overhead. The reference SSH controller allows 60 seconds. Stop new
placement and keep signaling available while draining. Verify zero active
sessions before stopping a node and abort on a failed observation. A
pre-drain alone does not change the adapters' declared budget checks.
Choose infrastructure with sufficient grace or explicitly approve a
shorter tested policy. Never extend a lease to finish a stale write.

Disable dependents first, drain queues and settle parked migrations. Keep
the original SQL owner, files and history available through retirement.
Remove host mounts and admission together, rebuild and verify readiness,
absent dispatch and retained data. For rollback select a prior compatible
pinned image, repeat the budget check and issue a new deployment generation.
Restore the backup for incompatible destructive schema changes.
