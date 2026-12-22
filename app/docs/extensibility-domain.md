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
`:extra_scope_loaders`, `:extra_default_roles`, `:extra_authorization_policies`
and `:extra_audit_sinks`. These run before the primary list. For example,
`config :goodbase, :extra_scope_loaders, billing: MyBilling.Loader` adds a
loader and `billing: false` removes it. Role entries can be lists. Invalid
callbacks and conflicting roles fail at startup.

## Migrating account registrations

You can upgrade with the existing keys. To move one callback, register a
[hook provider](hooks.md) under `GoodBase.Hooks, providers:` or
`:extra_hook_providers`. Core already declares the sources. Remove the old
registration (or disable its named entry) in the same deployment and restart.
If the module handles several callbacks, preserve the others when splitting it.

The tables abbreviate `GoodBase.` and use `Module[:option]` for config under
`:goodbase`. Each named extra belongs directly under `:goodbase`.

| Existing option and named extra | Retained entry point | Replacement and conflict |
| --- | --- | --- |
| `Accounts[:lifecycle_hooks]`, `:extra_lifecycle_hooks` | `Accounts.Lifecycle.run_hooks/2` and the account writes below | Use the matching check or action. A declared callback or host ID `lifecycle.<callback>.slot_N` matching an enabled slot raises `overlaps lifecycle slot`. |
| `Accounts[:scope_loaders]`, `:extra_scope_loaders` | `Accounts.ScopeLoader.load/2` | Contribute to `accounts.scope.installation` without an account or `accounts.scope.account` with one. A declared `load_scope` or `scope.load_scope.slot_N` match raises `overlaps scope slot`. |
| `Authorization[:policies]`, `:extra_authorization_policies` | `Authorization.Policy.check/3` | Use the host check `authorization.policy.check`. A declared `authorize` or `policy.authorize.slot_N` match raises `overlaps policy slot`. |
| `Authorization[:features]`, `:extra_permission_features` | `Authorization.Catalog.features/0` | Contribute to `authorization.features`. Overlapping modules, repeated built-ins and duplicate permission names fail validation. |
| `Authorization[:default_roles]`, `:extra_default_roles` | `Authorization.Catalog.role_templates/0` | Contribute templates to `authorization.default_roles`. Duplicate or reserved keys and normalized names fail. A key shared with a configured role reports its legacy slot. |
| `Audit[:sinks]`, `:extra_audit_sinks` | `Audit.log/4`, `Audit.Sinks.Multi.deliver/2` | Keep the sink registration. Duplicate modules fail validation. The action is private. |
| `Accounts[:account_metadata_validator]`, `Accounts[:user_metadata_validator]` | `Accounts.Metadata.changeset/3` | Keep one optional module/function pair per key. Invalid exports fail startup. There is no native metadata filter or second validator slot. |

For the first three rows, give a bridge its original callback identity, for
example `legacy: [{MyApp.Seats, :before_invite_member}]` on the handler.
`N` is the zero-based position in the effective legacy list. Boot and dispatch
check for overlap. They cannot infer which functions arbitrary callback code
calls. Repeating a module in one of these legacy lists fails validation.
Legacy callbacks precede the corresponding checks and actions, even those
with negative priorities. The separate retirement stage runs before deletion
callbacks while the owner is locked.
Use the [installation catalog procedure](extensibility-registries.md#installation-catalogs)
for features and roles. Keep features used in `safe_permissions` or
`external_permissions` in `Authorization[:features]`. Those two
[service account lists](../../docs/service-accounts.md#the-two-permission-lists)
accept product permissions only from there. Hook contributions do not count.

### Lifecycle contracts

| Legacy callback | Version 1 hook | Native input |
| --- | --- | --- |
| `before_create_account` | `accounts.create` check | Empty map, installation |
| `after_create_account` | `accounts.provision` action | Empty map, seeded account |
| `before_set_account_status` | `accounts.status.change` check | `status` |
| `before_invite_member` | `accounts.member.invite` check | Empty map after locked permission and role checks |
| `before_unlock_member` | `accounts.member.unlock` check | `account_user_id`, `user_id` before clearing `locked_at` |
| `before_delete_member`, `after_delete_member` | `accounts.member.delete` check, `accounts.member.cleanup` action | `account_user_id`, `user_id` before row deletion |
| `before_delete_account`, `after_delete_account` | `accounts.delete`, `accounts.cleanup` actions | Empty map, target account |
| `before_delete_user`, `after_delete_user` | `accounts.user.delete`, `accounts.user.cleanup` actions | `user_id`, installation |

Before running any deletion callbacks, managed writes run a host-only retirement
action for the locked target. `accounts.member.retire` receives `account_user_id`
and `user_id`. `accounts.retire` receives an empty map with the target account
in context. `accounts.user.retire` receives `user_id` at installation scope.
A later veto rolls back retirement along with the deletion.

The fields above have string keys and values. Keep the legacy callback if
you need private arguments such as the invitation email or owner. Only
member invitation, unlock and removal accept plugin handlers here. Provisioning,
status and account deletion identify the target without granting actor rights.
Use the domain write to run the full sequence. Direct calls outside a managed
transaction skip native actions.

`Accounts.invite_user_to_account/3` also stages `accounts.member.invited`
with `account_user_id` and `user_id` in the same transaction. The check and
event share the locked context and runtime. Configure [delivery](../../docs/hooks-delivery.md)
for live or durable observers. `accounts.member.locked`, `accounts.member.unlocked`
and `accounts.member.removed` carry the same two IDs. Repeating an unchanged
lock state stages nothing. Existing telemetry is independent.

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

Hooks run under the write transaction. The first error aborts it. Exceptions
roll back and propagate. Use `after_create_account/3` for provisioning and
`after_delete_member/2` for cleanup before the membership row is deleted.
Use the before-delete hooks to remove dependent rows that would prevent
account or user deletion. The corresponding after-delete hooks run after
the row is gone and can still roll back the transaction.

`Accounts.delete_account(scope, account)` permits an installation superadmin
or the selected account's owner with `account:manage`.
`Accounts.delete_user(scope, user)` permits self or a superadmin and checks
that owned accounts retain another unlocked owner. Both reject impersonation
and admin API keys.

Subscribe to `[:goodbase, :accounts, event]` for post-commit observations.
Events include `:account_created`, `:account_status_changed`, `:account_deleted`,
`:member_invited`, `:member_removed`, `:member_locked`, `:member_unlocked`,
`:user_registered`, `:user_confirmed`, `:user_email_updated`,
`:user_password_updated`, `:user_deleted`, `:admin_api_key_created` and
`:admin_api_key_revoked`. Service account and key changes have no telemetry event.
Use an audit sink for them. Handlers execute in the calling process. Enqueue a
transactional job for durable external work.

## Scopes, credentials and authorization

Implement `GoodBase.Accounts.ScopeLoader.load_scope/2` and return a scope
modified with `Scope.put_assign/3` or `Scope.merge_assigns/2`. Only assigns
are accepted. Loaders receive `:user`, `:account`, `:api` or `:mcp`. They do not
run for service accounts. List loaders for those under `loaders:` in
`config :goodbase, GoodBase.ServiceAccounts`. They receive `:service_account`,
both for API keys and for internal executions. Use
`Scope.get_assign/3` for reads. Refresh volatile entitlements in the write
transaction.

Native scope handlers receive a string `context` and see the completed legacy
assigns. Return items with string `key` and `value`. Later items win. Read the
map with `Scope.get_assign(scope, {GoodBase.Accounts.ScopeLoader, :account})`
or use `:installation`. Only the account hook accepts plugins. Account
contribution errors clear that enrichment. Installation errors raise.
Never treat assigns as grants.

`Accounts.update_account_metadata(scope, account, map)` checks
`account:manage`. `Accounts.update_user_metadata(scope, map)` updates the
signed-in user. Both replace the JSON object and audit the operation without
logging the data. A validator takes and returns an Ecto changeset.

Password validation defaults to 12–72 characters. Set `:min_length`,
`:max_length`, `:require_lowercase`, `:require_uppercase`, `:require_digit`
or `:require_symbol`, or supply a `:module` implementing
`GoodBase.Accounts.PasswordPolicy.validate/2`. Bcrypt still limits input
to 72 bytes.

Additional roles combine their configured permissions with each permission's
`default_roles`. Use a plain map in compile-time config or a
`GoodBase.Authorization.RoleTemplate` at runtime. Existing accounts keep
their roles. Use `Authorization.grant_to_template_roles/2` in migrations
to add grants to existing templates.

Implement `GoodBase.Authorization.Policy.authorize(scope, permission, resource)`.
Return `:continue`, `:allow`, `:deny` or `{:deny, reason}`. Any denial wins.
Use `Authorization.can?/3` for display and
`Authorization.permission_transaction(scope, permission, resource, fun)`
for writes. The existing shorter forms pass a nil resource.

The native policy receives only the permission string in `"permission"` and
the trusted context. Keep resource-specific checks in `authorize/3`. Both
stages can narrow existing grants. Rechecking the same permission for the
same principal and account recursively is denied.

## Audit delivery

Implement `GoodBase.Audit.Sink` with `enabled?/0`, `mode/0` and `deliver/1`.
A synchronous sink (`:sync`) may write to the shared repo and must return
`:ok` or `{:error, reason}`. Errors raise to abort the transaction.
Each `:async` sink receives its own PgFlow job. Keep sink modules registered
in async mode until queued deliveries drain.

Inside a managed transaction, the private `audit.sinks.deliver` action runs
the enabled group once if every sync sink exports `audit_database_local?/0`
returning `true` and every async enqueue uses `GoodBase.Repo`. Certify only
writes on the caller's connection. Otherwise the original dispatcher handles
the whole group. Existing `audit_deliver` jobs still use
`Audit.DeliverJob.run/1`. Missing or no longer async named sinks raise
`unregistered audit sink`. Sinkless jobs still use GoodAudit.

`Audit.log/4` accepts a scope, a membership or an actor such as
`{:system, "cron"}` or `{:service, "import", account_id}`.
The post-commit `[:goodbase, :audit, :logged]` event carries action,
resource type, outcome, tenant ID and enabled sink count. Set
`emit_telemetry_when_disabled: false` to suppress it when no sink is enabled.

## Installation providers

Register each provider with a stable key and `options: %{module: MyApp.Provider}`.
The kinds `:notification_source`, `:settings_source`, `:email_template_source`,
`:feature_flag_source`, `:storage_uploader`, `:hook_source`, `:hook_provider`
and `:rule_provider` use the corresponding existing callbacks. Use one
owner per event or template. A matching host slot can replace the package
entry or disable it with `false`. Construct providers without side effects
and let the host build the hook index before resolving handlers.

Named API, MCP, navigation and channel policies require installation
activation. Configure `registration_policies` under `GoodBase.Plugins`
with the exact `{plugin_id, kind, key, policy}` and action map. Recheck
authority at invocation and on deferred delivery. The [host example](../apps/goodbase/test/fixtures/plugins/app_packages/domain/host.exs)
shows the separate inbound webhook validator, impact provider and receiver
plug. Remove all three together on exclusion. Keep webhook secrets, OAuth
credentials and transport configuration in the host.
