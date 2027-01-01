# Plugin activation

Plugin activation binds admitted packages to an installation or to individual accounts and supervises their runtime workers. Run the umbrella migrations before enabling plugins. The core supervisor starts a local cache, registry, dynamic supervisor, and reconciler after PubSub, without any optional app or Horde cluster membership. An empty installation starts no plugin workers.

Coordinated deployments run signed post-deploy synchronization automatically after fleet convergence; see [deployment](../operations/deployment.md) and [data migrations](../operations/data-migrations.md). The direct sync commands in this guide apply only to standalone hosts.

## Activation modes

Every admission record requires `:activation`. Setting `:installation` applies host configuration to all existing and future accounts. Setting `:managed` lets the host assign the plugin to selected accounts. Setting `:account` lets authorized account members enable and configure the plugin themselves. Replace any older native `mode` key with `:activation` before upgrading, because admission fails when `:activation` is missing.

Account-scoped operations always read a current account binding. For an `:installation` plugin, that binding is a projection of the host generation. Sync retires incompatible approvals when authority changes. Native `:installation` entries appear read-only in account management with `host_managed: true` and `nil` for `revision` and `generation`. Managed assignments and receiver-only installation entries do not appear in account management.

For a native operation, call `GoodBase.Plugins.Access.authorize(scope, row, permission)`. Keep the returned reference and verify `Access.current?(ref)` before running delayed work. A new binding generation cannot revive an old reference. Recheck authority inside the permission transaction for writes, because discovery alone grants no later authority.

## Host configuration

Configure [plugin admission](plugins.md) alongside the hooks activation and delivery ports in your host app.

```elixir
config :goodbase, GoodBase.Hooks,
  activation: {GoodBase.Plugins.Activation, nil},
  delivery: {GoodBase.Hooks.DeliveryAdapter,
             with_effect: &GoodBase.Plugins.Activation.with_local_effect/3}
```

The default `GoodBase.Plugins.Installed` catalog reads admitted handlers and defaults to empty settings at version 1. It checks the installed OTP application version and PostgreSQL schema readiness. The account context checks account status and confirms that every required provider is active and compatible in the same account. Enable providers before dependents, and disable dependents before providers. With `DeliveryAdapter`, each node reconciles live plugin consumers automatically.

The default catalog supports workers, [rule choices](hook-rules.md), and `:surfaces` operations, and it reserves overrides against enabled rules automatically. Implement a custom catalog when you need host-specific settings schemas beyond the native scalar field types. Supply only the custom adapters your host needs.

```elixir
config :goodbase, GoodBase.Plugins.Activation,
  catalog: MyHost.AdmittedPlugins,
  secrets: MyHost.Versions,
  rules: MyHost.RuleReservations
```

Implement `GoodBase.Plugins.ActivationCatalog` against the same immutable installation used for hook admission. The `ready?(account_id, plugin_id)` callback must check application, schema, and account eligibility, and it must stay safe to call inside a transaction. `entries/0` returns a map keyed by plugin ID, where each normalized entry has this shape.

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

Use unique capability IDs. Handler IDs and worker keys are capability IDs. Map each override capability ID to its resolved hook key. Use the deterministic contract digest from admission. Drain incompatible nodes before reconfiguring. A missing or incompatible package blocks execution while keeping desired state, and disable stays available for cleanup. Configuration changes without overrides can proceed while another binding is blocked, while adding a new override requires compatible metadata across active bindings to rule out conflicts.

During a rolling deployment, keep handler declarations installed on every node until affected bindings are disabled or migrated. When the activation port runs, it rejects an unknown enabled owner even if another plugin still serves the hook key. Hook selection skips the activation port when there are no plugin candidates, so drain incompatible nodes before removing the last candidate for a guard.

## Deployment and host control

Keep both hooks ports configured for all three activation modes.

For standalone releases, run `mix goodbase.plugins.check` during the build and compare its fingerprint with `bin/goodbase eval 'GoodBase.Release.check_plugins!()'`. The check loads runtime config, including `config/user_app.runtime.exs`, so in `prod` set the variables `config/runtime.exs` requires, such as `DATABASE_URL`, `SECRET_KEY_BASE` and `MAILER_ADAPTER`; placeholder values work because the check does not connect. Run migrations before rollout. Once all nodes run the new release, run `bin/goodbase eval 'GoodBase.Release.sync_plugins!()'` before enabling new traffic. For a Mix deployment, run `mix run -e 'IO.inspect(GoodBase.Plugins.Host.sync())'` at the same stage. Follow the same sequence after a rollback.

Retry sync if the installation lock is busy. Projection repair logs account conflicts, continues with other accounts, and retries on later reconciliation sweeps. A `:blocked` status means initial validation failed. An `:interrupted` status retires an active generation while keeping the last approved configuration. Resolve missing settings or provider readiness before continuing, then run sync again to verify unchanged generations. Build checks and request intake never provision bindings.

An `:installation` plugin initially enables available capabilities with validated defaults. Configure `host_configuration: Shop.PluginDefaults` under `GoodBase.Plugins` to supply `configuration(plugin_id)`, returning `:default` or a complete attributes map like the one below. Use immutable secret references. The secret provider receives `:installation` for global credentials and the target account ID for account or managed credentials. Sync preserves explicit disables. Only deployment tooling should invoke sync.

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

These Elixir commands require an authenticated human superadmin, never an admin API key, and no public HTTP routes expose them. Installation state is authoritative while account projections are repaired, and a stale projection cannot authorize work. After changing an activation mode, run sync before serving traffic and approve any fresh assignments. To halt a rollout, pause intake, disable dependents before providers, and inspect queued attempts for retired generations. Retain endpoint secrets and inbox history for investigation. A compatible reactivation accepts new events only.

## Account management

Only admissions with `activation: :account` are editable through account management. Call `GoodBase.Plugins.Activation` with a current human membership scope. Reading inventory requires `plugins:view`, and mutations require `plugins:manage`. The account permission allowlist caps both permissions, and the calling web or API handler must verify the session or human OAuth grant independently.

Read state with `Activation.get(scope, plugin_id)` or `Activation.list(scope)`. Pass the observed revision to `enable/4`, `configure/4`, or `disable/3`; absent bindings start at revision `0`. Submit complete documents with atom keys `contract_id`, `settings_version`, `capabilities`, `settings`, and `secret_refs`. Settings use string keys with declared integer, boolean, string, or nested object fields. Fields are required unless marked `required: false` or given a `default`. Every effective enabled change retires the previous generation. Disabling retains configuration. An audit sink failure rolls back the transaction, so configure a durable audit sink if retention is required.

Each secret slot maps to a boolean required flag. Pass `:keep`, `:clear`, or `{:replace, immutable_version}` for each slot. The host secrets provider implements `fetch(target, plugin_id, slot, version, mode)`. Verify ownership and availability in both modes, returning `{:ok, :verified}` for `:verify` and `{:ok, value}` for `:resolve`. Any other return value blocks use. Save secret selections outside ambient transactions so preflight verification can run before locking. Keep provider credentials and revocation checks inside scoped adapters, and never log or persist effect invocation arguments.

Native `:settings` registrations take a positive `version` and a string-keyed `fields` map. Each field map uses string keys with `"type"` set to `"string"`, `"integer"`, or `"boolean"`, plus optional `"required"`, `"default"`, `"min"`, and `"max"`. Bounds apply to integer values or string lengths. On a settings version upgrade, the host retains matching fields, merges submitted changes, and validates the result. A `:secret_slots` registration maps each slot name to the local capability IDs allowed to read it. The secrets provider can implement `choices(account_id, plugin_id, slot)` returning `{:ok, [{safe_label, immutable_version}]}`. Expose only labels and opaque versions. Unavailable choices block editing. On a stale revision, reload current state before resubmitting. A `:services` registration must match host `grants`. The opt-in `GoodBase.Plugins.HostServices` adapter exposes `"account.time_zone"` to authorized action handlers and event consumers.

## Checking disable impact

The account plugin detail page shows binding health, worker leases, and affected rules. When the viewer holds `inbound_webhooks:view`, the disable confirmation also shows affected receiver and pending event counts whenever any exist. Review the revision and impact before disabling a plugin. Re-enabling creates a new generation, so disable and re-enable any suspended rules to bind them to that generation.

Apply migration `20261219093400` for hook delivery counters. Those counters track attempts for the current revision and can miss updates when storage is unavailable. Use business receipts for deduplication. Hook deliveries have no replay API, and inbound webhook replay requires the original active generation. `GoodBase.Plugins.Diagnostics.fetch/2` rechecks caller access and the binding after collecting diagnostics.

## Native runtime ownership

Register a supervisor module implementing `child_spec(context)`. A `:node` child runs on every node. A `:cluster` child runs on one node under a shared lease keyed by plugin ID and runtime key, after you apply migration `20261224110000`. Both shared scopes receive `plugin_id`, `key`, `scope`, `shutdown_ms`, and three gated callbacks without account authority, while `:cluster` also receives `fence`. Pass a fresh access reference to `context.execute.(ref, fun)`, `context.write.(ref, fun)`, or `context.effect.(ref, fun)`. `execute` admits preparation only, so guard every write and external effect separately. Transactional writes must return a tagged result tuple.

An `:account` child holds a per-binding lease and receives `plugin_id`, `key`, `scope`, `account_id`, `generation`, `fence`, `shutdown_ms`, and unary `write` and `effect` gates. A lease takeover increments `fence`, so the old owner's database writes fail even if the old process stays alive. External effects already sent cannot be recalled; use idempotency keys or enforce the fence at the destination.

A `:workload` registration names an atom ID and a PgFlow job module. Select workloads with `GOODBASE_WORKLOADS=otp_app:workload`. Producers can enqueue jobs without running consumers. Define the job with `perform do &__MODULE__.execute_authorized/2 end` and resolve the original account and actor at execution time. Recheck the current grant and captured generation for account-mode work.

## Vault namespaces

A plugin that stores encrypted data declares its vault namespaces through a `:vault_namespace` registration. Because it is infrastructure, set `capability: nil` and `owns: false`. Set `options` to `%{module: ...}`, where the module implements `GoodBase.Vault.Source`. Add `:vault_namespace` to the admission record's `allowed_kinds`.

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

Every namespace ID must start with the plugin ID and a dot, such as `"acme.events."`. The vault reads these registrations at boot and halts startup on any invalid declaration. Store encrypted values with `GoodBase.Vault.Encrypted.Binary` or `GoodBase.Vault.Encrypted.Map`. Each namespace uses `GOODBASE_VAULT_KEY_ACME__EVENTS__CREDENTIALS` when set, and otherwise derives a key from `GOODBASE_VAULT_KEY`. Setting `key: :dedicated` requires the namespace's own environment variable. See [platform extensions](platform.md#encryption-at-rest) for the remaining declaration keys and custom key sources. Namespaces do not isolate plugins from one another, because any code in the release can decrypt any namespace.

## Consumers and recovery

Authorize the domain operation first. For a local write, acquire the shared installation lock before account access, then validate the account binding before locking domain rows. Call `Activation.resolve(target, plugin_id, capability_id)` for a new receiver and `Activation.check(ref, capability_id)` to revalidate a captured reference inside the write transaction, where `target` is `:installation` or `{:account, account_id}`. Roll back the transaction on errors. Rule writers call `Activation.reservations(account_id)` under the account lock before editing reservations, and the configured rules module implements `conflict?(account_id, keys)` in that same transaction.

Capture the exact binding at emit time. Each external call runs `Activation.with_effect(context, binding, capability, fun)` outside a transaction. An optional fifth argument checks caller authority under the final locks and returns `:ok` or an error. Committing admits one immediate call, and a disable can complete while that call finishes. Treat stale work as terminal, retry temporary unavailability with bounds, and send an idempotency key to remote systems.

Scheduled worker callbacks implement `tick(key, context, services)`. Intervals and timeouts are in milliseconds. Call `services.write.(fn -> {:ok, result} end)` for local transactions and `services.effect.(fn invocation -> ... end)` for external calls. Return `:ok` or a tagged error, and keep all work inside the tick. The context carries `fence` for downstream systems.

Each 30-second database lease renews every 10 seconds independently of the tick, with PostgreSQL computing expiry in UTC. Local writes hold a `FOR KEY SHARE` row lock so lease renewal can update `expires_at`, while takeover requires an exclusive row lock. Claim attempts use `FOR UPDATE SKIP LOCKED` and set a 150 ms transaction-local `lock_timeout` for other contention. The reconciler retries failed starts. The first tick runs immediately after lease acquisition, including after takeover, and the configured interval runs from tick completion to the next tick on that owner. A live adapter receives `{binding, key, via_name}` as its temporary child argument and registers under `via_name` on every node. Delivery still validates each invocation.

Run `GoodBase.Plugins.Reconciler.status/0` and `GoodBase.Plugins.Reconciler.repair/0` from a trusted host console. Repair scans active accounts in pages and restarts missing children, while PubSub hints speed up periodic sweeps. Monitor `[:goodbase, :plugins, event]` telemetry for `:sweep`, `:stale`, `:worker_failure`, and `:notification_failure`. A running worker process alone carries no authority.

The [package tests](../../app/apps/goodbase/test/goodbase/plugins/package_test.exs) cover admission, account activation, the invitation pilot, and both transports together. Rule reservations and credential providers use host adapters. [Plugin testing](plugin-testing.md) lists the tests and budgets each plugin repository ships.

## Replacement and removal

Before replacing or rolling back a release, inspect every serving node with `bin/data-migrations shutdown` and inspect the pinned target image with the offline `bin/data-migrations budget` command. The standalone Fly and SSH adapters run this check on resume as well. A failed inventory cannot establish a first install. Supply measured values for `GOODBASE_PROVIDER_DEADLINE_MS` and `GOODBASE_HOST_SHUTDOWN_MS`. Reserve host shutdown time plus the sum of every runtime's child shutdown timeout and 1,500 ms of owner overhead, including owners that are no longer selected. A runtime child defaults to 5,000 ms. Larger shutdown requests require a `lifecycle_limits: %{key => ms}` map on that plugin's admission record in `:extra_plugins` or `:admitted`, keyed by the runtime's string `key`. Setting `:lifecycle_limits` under `config :goodbase, GoodBase.Plugins` is rejected at boot.

The [WebRTC package](https://github.com/agoodway/goodbase-plugin-webrtc/blob/main/test/fixtures/package/README.md) reserves 305,000 ms for its 300,000 ms drain, 5,000 ms each for `NodeMonitor` and `SessionSupervisor`, and 1,500 ms for its owner. The total of 316,500 ms exceeds Fly's 300,000 ms ceiling even before host overhead, while the reference SSH controller allows 60 seconds. Stop new placement and keep signaling available while draining. Verify zero active sessions before stopping a node, and abort on a failed observation. A pre-drain alone does not change the adapters' declared budget checks. Choose infrastructure with enough grace time or approve a shorter tested policy explicitly. Never extend a lease to finish a stale write.

Disable dependents before providers, drain queues, and settle parked data migrations. Keep the original SQL owner, migration files, and ledger history available through retirement. Remove host mounts and plugin admission together, rebuild, and verify readiness, absent dispatch, and retained data. For rollback, select a compatible prior pinned image, repeat the shutdown budget check, and issue a new deployment generation. Restore a database backup when rolling back incompatible destructive schema changes.
