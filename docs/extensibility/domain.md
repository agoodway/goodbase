# Extending the account domain

Keep implementations in your own umbrella app. Place registrations in
`config/user_app.exs`. Only register modules you have implemented.

```elixir
config :goodbase, GoodBase.Accounts,
  lifecycle_hooks: [MyApp.AccountLifecycle],
  scope_loaders: [MyApp.PlanLoader],
  account_metadata_validator: {MyApp.Metadata, :validate_account},
  user_metadata_validator: {MyApp.Metadata, :validate_user}

config :goodbase, GoodBase.Accounts.PasswordPolicy,
  min_length: 14,
  require_digit: true

config :goodbase, GoodBase.Authorization,
  default_roles: [%{key: :viewer, name: "Viewer", permissions: ["members:view"]}],
  policies: [MyApp.Entitlements]

config :goodbase, GoodBase.Audit,
  sinks: [GoodBase.Audit.Sinks.GoodAudit, MyApp.LocalAudit]
```

Optional apps register named entries under `:extra_lifecycle_hooks`,
`:extra_scope_loaders`, `:extra_default_roles`, `:extra_authorization_policies`,
and `:extra_audit_sinks`. Those entries run before the primary list. For
example, `config :goodbase, :extra_scope_loaders, billing: MyBilling.Loader`
adds a loader, and `billing: false` removes it. Role entries can be lists.
Startup fails if a callback is invalid or if two roles conflict.

## Migrating account registrations

You can upgrade using the existing config keys. To move one callback, register a
[hook provider](hooks.md) under `GoodBase.Hooks, providers:` or
`:extra_hook_providers`. Core already declares the hook sources. Remove the old
registration, or disable its named entry, in the same deployment and restart.
If a module handles several callbacks, keep the remaining ones when you split it.

The table below omits the `GoodBase.` prefix and writes `Module[:option]` for
options under `:goodbase`. Each named `:extra_*` key sits directly under
`:goodbase`.

| Existing option and named extra | Retained entry point | Replacement and conflict |
| --- | --- | --- |
| `Accounts[:lifecycle_hooks]`, `:extra_lifecycle_hooks` | `Accounts.Lifecycle.run_hooks/2` and the account writes below | Use the matching check or action. A declared callback or host ID `lifecycle.<callback>.slot_N` that matches an enabled slot raises `overlaps lifecycle slot`. |
| `Accounts[:scope_loaders]`, `:extra_scope_loaders` | `Accounts.ScopeLoader.load/2` | Contribute to `accounts.scope.installation` without an account or `accounts.scope.account` with one. A declared `load_scope` callback or `scope.load_scope.slot_N` ID that matches an enabled slot raises `overlaps scope slot`. |
| `Authorization[:policies]`, `:extra_authorization_policies` | `Authorization.Policy.check/3` | Use the host check `authorization.policy.check`. A declared `authorize` callback or `policy.authorize.slot_N` ID that matches an enabled slot raises `overlaps policy slot`. |
| `Authorization[:features]`, `:extra_permission_features` | `Authorization.Catalog.features/0` | Contribute to `authorization.features`. Validation rejects overlapping modules, repeated built-ins, and duplicate permission names. |
| `Authorization[:default_roles]`, `:extra_default_roles` | `Authorization.Catalog.role_templates/0` | Contribute templates to `authorization.default_roles`. Validation rejects duplicate keys, reserved keys, and duplicate normalized names. A key shared with a configured role reports its legacy slot. |
| `Audit[:sinks]`, `:extra_audit_sinks` | `Audit.log/4`, `Audit.Sinks.Multi.deliver/2` | Keep the sink registration. Validation rejects duplicate modules. The internal delivery action is private. |
| `Accounts[:account_metadata_validator]`, `Accounts[:user_metadata_validator]` | `Accounts.Metadata.changeset/3` | Keep one optional module and function pair per key. Startup rejects invalid exports. Goodbase provides no native metadata filter and no second validator slot. |

For the first three rows, give a bridge handler its original callback identity,
such as `legacy: [{MyApp.Seats, :before_invite_member}]`. In the slot IDs above,
`N` is the zero-based position in the effective legacy list. Boot and dispatch
check for overlap, though they cannot infer which functions arbitrary callback
code calls. Validation fails if a module appears more than once in one of these
legacy lists. Legacy callbacks always run before the matching native checks and
actions, even when a native handler sets a negative priority. The separate
retirement stage runs before deletion callbacks while the owner row is locked.

Use the [installation catalog procedure](registries.md#installation-catalogs)
for permission features and default roles. Keep features used in
`safe_permissions` or `external_permissions` in `Authorization[:features]`.
Those two [service account lists](../auth/service-accounts.md#the-two-permission-lists)
accept product permissions only from `Authorization[:features]`. Hook
contributions do not count toward them.

### Lifecycle contracts

| Legacy callback | Version 1 hook | Native input |
| --- | --- | --- |
| `before_create_account` | `accounts.create` check | Empty map at installation scope |
| `after_create_account` | `accounts.provision` action | Empty map for the seeded account |
| `before_set_account_status` | `accounts.status.change` check | `status` |
| `before_invite_member` | `accounts.member.invite` check | Empty map after locked permission and role checks |
| `before_unlock_member` | `accounts.member.unlock` check | `account_user_id` and `user_id` before clearing `locked_at` |
| `before_delete_member`, `after_delete_member` | `accounts.member.delete` check, `accounts.member.cleanup` action | `account_user_id` and `user_id` before row deletion |
| `before_delete_account`, `after_delete_account` | `accounts.delete`, `accounts.cleanup` actions | Empty map for the target account |
| `before_delete_user`, `after_delete_user` | `accounts.user.delete`, `accounts.user.cleanup` actions | `user_id` at installation scope |

Before running any deletion callbacks, managed writes run a host-only retirement
action for the locked target. `accounts.member.retire` receives `account_user_id`
and `user_id`. `accounts.retire` receives an empty map with the target account
in context. `accounts.user.retire` receives `user_id` at installation scope.
A later veto rolls back retirement along with the deletion.

The fields in the table above use string keys and string values. Keep the legacy
callback if you need private arguments such as the invitation email or owner.
Only member invitation, unlock, and removal accept plugin handlers here.
Provisioning, status changes, and account deletion identify the target without
granting actor rights. Call the domain write function to run the full sequence.
Direct calls outside a managed transaction skip native actions.

`Accounts.invite_user_to_account/3` also stages `accounts.member.invited`
with `account_user_id` and `user_id` in the same transaction. The check and
event share the locked context and runtime. Configure [delivery](hooks-delivery.md)
for live or durable observers. `accounts.member.locked`, `accounts.member.unlocked`,
and `accounts.member.removed` carry the same two IDs. Repeating an unchanged
lock state stages nothing. Existing telemetry events stay independent.

## Transactional hooks

```elixir
defmodule MyApp.AccountLifecycle do
  use GoodBase.Accounts.Lifecycle

  def before_invite_member(scope, _email, _opts) do
    if MyApp.Billing.seat_available?(scope.account.id),
      do: :ok,
      else: {:error, :seat_limit_reached}
  end
end
```

Lifecycle hooks run inside the write transaction. The first error aborts the
transaction, and exceptions roll back and propagate. Use `after_create_account/3`
for provisioning and `after_delete_member/2` for cleanup before Goodbase deletes
the membership row. Use `before_delete_account/2` and `before_delete_user/2` to
remove dependent rows that would block account or user deletion.
`after_delete_account/2` and `after_delete_user/2` run after the row is gone and
can still roll back the transaction.

`Accounts.delete_account(scope, account)` permits an installation superadmin
or the selected account's owner with `account:manage`.
`Accounts.delete_user(scope, user)` permits self-deletion or a superadmin and
checks that every owned account retains another unlocked owner. Both functions
reject impersonation, admin API keys, and service accounts.

Subscribe to `[:goodbase, :accounts, event]` for post-commit telemetry.
Events include `:account_created`, `:account_status_changed`, `:account_deleted`,
`:member_invited`, `:member_removed`, `:member_locked`, `:member_unlocked`,
`:user_registered`, `:user_confirmed`, `:user_email_updated`,
`:user_password_updated`, `:user_deleted`, `:admin_api_key_created`, and
`:admin_api_key_revoked`. Service account and credential changes emit no
telemetry event, so use an audit sink for them. Telemetry handlers execute in
the calling process. Enqueue a transactional job for durable external work.

## Scopes, credentials and authorization

Implement `GoodBase.Accounts.ScopeLoader.load_scope/2` and return a scope
modified with `Scope.put_assign/3` or `Scope.merge_assigns/2`. Goodbase keeps
only changes to assigns. Loaders receive `:user`, `:account`, `:api`, or `:mcp`.
They do not run for service accounts. List service account loaders under
`loaders:` in `config :goodbase, GoodBase.ServiceAccounts`. Those loaders
receive `:service_account` for both API keys and internal executions. Use
`Scope.get_assign/3` to read assigns. Refresh volatile entitlements inside the
write transaction.

Native scope handlers receive a string `context` and see the completed legacy
assigns. Return items with string `key` and `value` fields. Later items win.
Read the resulting map with
`Scope.get_assign(scope, {GoodBase.Accounts.ScopeLoader, :account})` or use
`:installation`. Only the account hook accepts plugins. Account contribution
errors clear that enrichment, while installation errors raise. Never treat
assigns as authorization grants.

`Accounts.update_account_metadata(scope, account, map)` checks
`account:manage`. `Accounts.update_user_metadata(scope, map)` updates the
signed-in user. Both replace the JSON object and audit the operation without
logging the metadata values. A validator receives and returns an Ecto changeset.

Password validation defaults to 12 to 72 characters. Set `:min_length`,
`:max_length`, `:require_lowercase`, `:require_uppercase`, `:require_digit`,
or `:require_symbol`, or supply a `:module` that implements
`GoodBase.Accounts.PasswordPolicy.validate/2`. Bcrypt still limits input
to 72 bytes.

Additional roles combine their configured permissions with each permission's
`default_roles`. Use a plain map in compile-time config or a
`GoodBase.Authorization.RoleTemplate` struct at runtime. Existing accounts keep
their existing roles. Call `Authorization.grant_to_template_roles/2` in
migrations to add grants to existing template roles.

Implement `GoodBase.Authorization.Policy.authorize(scope, permission, resource)`.
Return `:continue`, `:allow`, `:deny`, or `{:deny, reason}`. Any denial wins.
Use `Authorization.can?/3` for display checks and
`Authorization.permission_transaction(scope, permission, resource, fun)` for
writes. The shorter two-argument and three-argument forms pass a `nil` resource.

The native policy check receives only the permission string in `"permission"`
and the trusted context. Keep resource-specific checks in `authorize/3`. Both
stages can narrow existing grants. Recursive checks for the same permission,
principal, and account fail as unauthorized.

## Audit delivery

Implement `GoodBase.Audit.Sink` with `enabled?/0`, `mode/0`, and `deliver/1`.
A synchronous `:sync` sink may write to the shared repo and must return `:ok`
or `{:error, reason}`. Errors raise to abort the transaction. Each `:async`
sink receives its own PgFlow job. Keep sink modules registered in async mode
until queued deliveries finish draining.

Inside a managed transaction, the private `audit.sinks.deliver` action runs
the enabled group once if every `:sync` sink exports `audit_database_local?/0`
returning `true` and every `:async` enqueue targets `GoodBase.Repo`. Certify
only sinks whose sole effects are writes on the caller's connection. Otherwise
the standard dispatcher handles the whole group. Existing `audit_deliver` jobs
still run through `Audit.DeliverJob.run/1`. If a queued job names a sink that
is missing or no longer runs in `:async` mode, `Audit.DeliverJob.run/1` raises
`unregistered audit sink`. Jobs without a sink field still target GoodAudit.

`Audit.log/4` accepts a scope, a membership, an admin API key, or an actor
tuple such as `{:system, "cron"}` or `{:service, "import", account_id}`.
The post-commit `[:goodbase, :audit, :logged]` event carries the action,
resource type, outcome, tenant ID, and enabled sink count. Set
`emit_telemetry_when_disabled: false` to suppress the event when no sink is
enabled.

## Installation providers

Register each provider with a stable key and `options: %{module: MyApp.Provider}`.
The kinds `:notification_source`, `:settings_source`, `:email_template_source`,
`:feature_flag_source`, `:storage_uploader`, `:hook_source`, `:hook_provider`,
and `:rule_provider` use the matching existing callbacks. Assign one owner per
event or template. A matching host slot can replace the package entry or
disable it with `false`. Construct providers without side effects and let the
host build the hook index before resolving handlers.

Named API, MCP, navigation, and channel policies require installation
activation. Configure `:registration_policies` on each plugin's `:extra_plugins`
or `:admitted` record as a map from `{kind, key, policy}` to a non-empty action
map. Setting `:registration_policies` directly under `config :goodbase,
GoodBase.Plugins` raises an error at boot. Recheck authority at invocation and
on deferred delivery. The [host example](../../app/apps/goodbase/test/fixtures/plugins/app_packages/domain/host.exs)
shows the separate inbound webhook validator, impact provider, and receiver
plug. When you exclude the webhooks app, remove all three entries together.
Keep webhook secrets, OAuth credentials, and transport configuration in the
host.
