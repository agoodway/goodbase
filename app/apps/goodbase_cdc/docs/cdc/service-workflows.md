# Service execution for CDC workflows

Wave 3 uses the [core service account contract](https://github.com/agoodway/goodbase/blob/main/docs/service-accounts.md) and the
[trigger runtime](../../TRIGGERS.md). Both the ordinary
CDC deployment and service execution require explicit configuration. Human
membership grants keep their original API and live membership checks.

## Enable one account-wide target

Apply the [CDC installation migration](../../priv/repo/migrations/20261227000200_install_cdc.exs) after the core identity migrations and
deploy compatible workers before enabling service grants. Register a reviewed
product module and its catalogued permission. Merge with any existing resolver,
loader and permission lists. Only configure this resolver when CDC is installed.

```elixir
config :goodbase, GoodBase.ServiceAccounts,
  safe_permissions: ["tickets:view"],
  resolvers: [cdc: GoodBase.CDC.Triggers.Service]

config :goodbase_cdc, GoodBase.CDC.Triggers.Service, [MyApp.IndexTickets]
```

The target must be safe for account-wide use with the rule's single permission.
The resolver permits only the nil resource check. Resource-scoped grants,
owner-only visibility and additional permissions are unsupported. Check record
ownership and revision in the target under the current account lock. Keep
`cdc_authorized?/2` side-effect free. Every PgFlow step must call
`Dispatch.step(__MODULE__, ctx)`. Register the product target for an action,
not the shared action worker. Service configuration grants no spending authority.

Use a live human member with `cdc:manage`, the target permission,
`service_accounts:delegate` and `service_accounts:view` for the service lookup.
Create and assign the identity separately using the core management API.

```elixir
{:ok, grant_id} = GoodBase.CDC.Triggers.grant(manager, "index",
  {:service_account, bot.id, bot.generation})
```

The deployment digest pins the rule, target and permission. The grant pins the
account, service generation and grantor. Its marker must commit before eligible
changes. The grantor can leave. Suspension, revocation or permission changes
invalidate the old generation. Resume never revives it. Explicitly revoke the
old grant with `Triggers.revoke(manager, grant_id)` and create a new one.

## Operation and rollback

Admission and replay check a locked intent. Backfill checks the current human
requester and the original executor during enumeration and dispatch. Only the
opaque execution UUID enters PgFlow. The immutable execution → intent → grant
chain binds each attempt to one principal. Workers verify the active task, run,
input, stream, digest and current authority again before effects. Local retries
reuse the effect key. A revoked run stops at the next check. An already locked
transaction can finish before a concurrent revocation commits.

Inspect `cdc_trigger_events` by account and grant for management, admission,
effect and denial records. Join by execution ID to the admission event for the
run ID. Core `execution_events` also records successful guarded service
transactions. The admission reference there is the intent UUID. Step references
are execution UUIDs. CDC records a system actor for worker authorization denials.
No event stores projected inputs or raw errors.

For rollback, stop admission, revoke grants and drain or reconcile outstanding
runs before removing the resolver and target list. Keep the additive schema
while service history exists. The down migration restores mandatory membership
fields and will refuse to convert service grants. Remove the optional app's
configuration when excluding CDC. Core has no dependency on this resolver.
