# Service execution for CDC workflows

Service execution builds on the [core service account contract](../../auth/service-accounts.md) and the [trigger runtime](triggers.md). Both ordinary CDC capture and service execution require explicit configuration. Human membership grants keep their original API and live membership checks.

## Enable one account-wide target

Apply the [CDC installation migration](../../../app/apps/goodbase_cdc/priv/repo/migrations/20261227000200_install_cdc.exs) after the core identity migrations and deploy compatible workers before enabling service grants. Register a reviewed product module and its catalogued permission, and merge these entries with any existing resolver, loader, and permission lists. Configure this resolver only when CDC is installed.

```elixir
config :goodbase, GoodBase.ServiceAccounts,
  safe_permissions: ["tickets:view"],
  resolvers: [cdc: GoodBase.CDC.Triggers.Service]

config :goodbase_cdc, GoodBase.CDC.Triggers.Service, [MyApp.IndexTickets]
```

The target must be safe for account-wide execution under the rule's single permission. The resolver permits only the `nil` resource check. Resource-scoped grants, `:owner` visibility, and additional permissions are unsupported. Verify record ownership and revision in the target under the current account lock, and keep `cdc_authorized?/2` side-effect free. Every PgFlow step must call `GoodBase.CDC.Triggers.Dispatch.step(__MODULE__, ctx)`. For an action rule, list the product target module rather than `GoodBase.CDC.Triggers.ActionJob`. Service configuration grants no spending authority.

Use a live human member with `cdc:manage`, the target permission, `service_accounts:delegate`, and `service_accounts:view` for the service account lookup. Create and assign the service account separately through the core management API:

```elixir
{:ok, grant_id} = GoodBase.CDC.Triggers.grant(manager, "index",
  {:service_account, bot.id, bot.generation})
```

The deployment digest pins the rule, target, and permission. The grant pins the account, service generation, and grantor. Its activation marker must commit before eligible changes occur. If the grantor later leaves, the grant stays active. Suspension, revocation, or a permission change invalidates the old generation, and resuming the service account never revives it. Revoke the old grant explicitly with `GoodBase.CDC.Triggers.revoke(manager, grant_id)` and create a new grant for the new generation.

## Operation and rollback

Admission and replay check a locked intent. Backfill checks both the current human requester and the original executor during enumeration and dispatch. Only the opaque execution UUID enters PgFlow. The immutable execution, intent, and grant chain binds each attempt to one principal. Workers verify the active task, run, input, stream, digest, and current authority again before applying effects. Local retries reuse the effect key. A revoked run stops at the next check, though an already locked transaction can finish before a concurrent revocation commits.

Inspect `cdc_trigger_events` by account and grant for management, admission, effect, and denial records. Join by execution ID to the admission event to find the PgFlow run ID. Core `execution_events` also records successful guarded service transactions. There, the admission reference is the intent UUID and step references are execution UUIDs. CDC records a system actor for worker authorization denials. Neither table stores projected inputs or raw errors.

To roll back service execution, stop admission, revoke grants, and drain or reconcile outstanding runs before removing the resolver and target list. Keep the CDC schema while stream and trigger history exists, because rolling back `20261227000200_install_cdc.exs` drops `cdc_preserve_binding()` and all CDC tables. Remove the CDC configuration when excluding `goodbase_cdc`. Goodbase core has no dependency on `GoodBase.CDC.Triggers.Service`.
