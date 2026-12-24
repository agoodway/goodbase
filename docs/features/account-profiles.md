# Account profiles

A superadmin can restrict one REST API operation without changing its MCP equivalent, or restrict an MCP tool without changing REST. A grant still requires the caller's existing permissions, scopes, and plugin access. Keep operator recovery, identity, billing, rollout flags, personal preferences, and rate limits separate from account profiles.

With no configuration, ordinary access checks stay in force and the two built-in counters (`usage.api` and `usage.mcp`) have unlimited capacity. An account follows the installation default until an operator or system actor assigns a profile. Clearing an assignment returns the account to the installation default. When no default is configured, only installation and account values apply.

## Configure a release

Put product configuration in `app/config/user_app.exs`. Use the exact keys returned by `list_operations`. The example below assumes the running account MCP server includes `whoami`.

```elixir
config :goodbase, GoodBase.AccountProfiles,
  default: "standard",
  values: %{"api" => "allow", "mcp" => "read_only"},
  locks: %{"mcp.operation.whoami" => "deny"},
  profiles: [
    %{key: "standard", label: "Standard", ownership: :managed,
      values: %{"usage.api" => 100_000}},
    %{key: "partner", label: "Partner", ownership: :customizable,
      values: %{"usage.api" => 200_000, "mcp" => "allow"}}
  ]
```

Managed profiles take all values from the configuration file. Customizable profiles store operator changes separately so a reset restores the file values. Create a custom profile in PostgreSQL with `{"action":"create","key":"trial","label":"Trial","values":{"usage.mcp":500}}`. Duplicate a profile to copy its effective values without copying account exceptions. A profile key stays stable when you change its label.

Resolution stops at the first layer that defines a value:

1. Configuration locks
2. Active temporary account override
3. Permanent account override
4. Profile administrator value
5. Profile file value
6. Global administrator value
7. Installation file value
8. Built-in default

Within each layer, `api.operation.ID` takes precedence over `api.group.GROUP`, which takes precedence over `api`. MCP uses the same pattern with `mcp`. When multiple locks match, the most restrictive lock wins. Access values are `allow`, `read_only`, and `deny`, where `read_only` uses each operation's declared access scopes. New operations inherit their group or interface (`api` or `mcp`) policy and require review. Resetting a key removes its value, while `false`, `0`, and `"unlimited"` are explicit values. At the exact expiry timestamp, the lower layer applies immediately even if background workers are offline.

## Monthly provider limits

Set a separate key for each spending dimension. The example below allows up to $100 per account each UTC calendar month, with lower caps on individual categories.

```elixir
%{"spending.monthly.total" => 100_000_000_000,
  "spending.monthly.category.agent" => 75_000_000_000,
  "spending.monthly.category.support" => 20_000_000_000,
  "spending.monthly.category.search" => 15_000_000_000,
  "spending.monthly.category.other" => "unlimited"}
```

Place these keys in a profile's `values` map. Each key accepts an integer from `0` through `9_007_199_254_740_991` USD nanodollars or the exact string `"unlimited"`. One dollar equals 1,000,000,000 nanodollars. Omit a key to inherit from a lower layer. A limit of `0` blocks even a metered call with a zero quoted price. Product categories use the same prefix with a registered category slug. Locks and overrides match the exact key. The monthly total and category limits are independent, and both apply alongside mandatory Spending controls.

Only superadmin operators can edit these financial settings. Ordinary account profile and expiration reads omit financial overrides, and account spending reports require live `spending:view`. Enable account threshold notices by setting `"spending_thresholds" => true` inside the `"alerts"` map. Financial threshold and expiry notices use the separate `account_profiles:spending` notification kind. Deferred delivery and inbox reads recheck `spending:view` so a member who loses that permission stops seeing those notices. Profile rollups attribute each call to the profile active at reservation time. Limits apply per account, including accounts on the implicit default profile.

For an existing ledger, complete the [spending migration and verification](spending.md#upgrade-an-active-ledger) before activating monthly limits. Preview any reduction against existing exposure. Lowering a limit keeps prior liabilities intact and can block later calls.

## System profile assignments

Trusted internal apps, such as billing, can move an account between active profiles without a superadmin preview by calling `GoodBase.AccountProfiles.assign_system/3` or `GoodBase.AccountProfiles.clear_system_assignment/2`:

```elixir
GoodBase.AccountProfiles.assign_system(account.id, "team",
  actor: {:system, "payments"},
  reason: "stripe subscription sub_123 active",
  metadata: %{"subscription_id" => "sub_123"}
)
```

Both functions require a `{:system, name}` or `{:service, name}` actor (never a user scope) and a non-empty `reason`. They run inside an enclosing `GoodBase.Repo.transaction/2` under the policy writer lock, return without writing when the account is already in the requested state, and leave operator locks and account overrides untouched. Each actual change records a history entry visible in `/admin/account-profiles`, emits an assignment outbox event, writes an audit entry, and invalidates any in-flight operator preview for that account. These functions are available only in Elixir and are not exposed over REST or MCP.

## Deploy and recover

1. Back up the database and save the previous release configuration. Run `bin/goodbase eval "GoodBase.Release.migrate()"`. Deploy enforcement-capable readers on every node before activating restrictions. Node startup and shutdown never reconcile configuration files automatically.
2. From the running release, run `bin/goodbase rpc 'IO.inspect(GoodBase.AccountProfiles.Reconciler.dry_run(), limit: :infinity)'`. Review the before and after values and the current generation, and confirm the expected definition providers are installed.
3. Run `bin/goodbase rpc 'IO.inspect(GoodBase.AccountProfiles.Reconciler.apply(0))'` with the reviewed generation in place of `0`. A stale generation returns `{:error, :stale_generation}` and requires a new dry run. Start with an unassigned profile and one canary account. Check REST and MCP access with existing credentials, the usage balance, and operator access before assigning the profile broadly.
4. To retire a default profile, supply a replacement default. The reconciler pins accounts on the retiring default to that profile, and marks removed profiles as orphaned while keeping their last value snapshot. Reassign those accounts, recover the orphan as a custom profile, or restore its definition after review with `Reconciler.apply(generation, Keyword.put(Config.configured(), :reviewed, ["standard"]))` using modules under `GoodBase.AccountProfiles`. Archived and orphaned profiles reject new assignments. Deleting an assigned custom profile requires a `replacement_id`.
5. To roll back, drain incompatible writers, deploy the prior configuration file on an enforcement-capable release, run `dry_run/0`, and apply against the current generation. Review orphan restorations and explicit assignments separately. Keep the tables, receipts, and audit history. Verify both REST and MCP interfaces and check notification delivery after workers recover. Never serve restricted accounts from a release that lacks policy enforcement.

## Product definitions and usage

Register definition providers by keyword so optional apps can add their own definitions:

```elixir
config :goodbase, :extra_profile_sources, invoices: MyApp.InvoicePolicy

defmodule MyApp.InvoicePolicy do
  @behaviour GoodBase.AccountProfiles.Source
  @behaviour GoodBase.Usage.Resource
  alias GoodBase.AccountProfiles.Definition

  def definitions do
    [
      %Definition{key: "exports", kind: :limit, default: 100_000,
        meter: :consumption, period: :month, mode: :hard},
      %Definition{key: "invoices", kind: :limit, default: 500,
        meter: :resource, period: :none, provider: __MODULE__},
      %Definition{key: "retention_days", kind: :setting, type: :integer, default: 90},
      %Definition{key: "export_enabled", kind: :capability, default: true}
    ]
  end

  def count(account_id), do: MyApp.Invoices.count(account_id)
  def counts(account_ids), do: MyApp.Invoices.counts(account_ids)
end
```

Resource providers implement `count/1` for a single account and `counts/1` for profile previews and applies. For each batch of up to 500 account IDs, `counts/1` should group the query by account ID and return a map of account IDs to counts. Any omitted account ID counts as zero. Resource and concurrent meters always use a lifetime window (`:none`).

Call `GoodBase.Usage.consume(account_id, "exports", 1, export_id)` for an idempotent debit. An event ID belongs to one account and key across all periods. Call `GoodBase.Usage.reserve/4` before starting work, then call `GoodBase.Usage.commit(receipt, actual_units)` or `GoodBase.Usage.cancel(receipt)` when work finishes. Pending reservations expire after 15 minutes. Concurrent work holds a reservation until you cancel it or the lease expires. Wrap every resource write path in `GoodBase.Usage.mutate(account_id, "invoices", fn -> Repo.insert(changeset) end)` using the same repo and transaction, and call `GoodBase.Usage.recount/2` to repair stored totals.

Periods use UTC calendar months (`:month`), UTC days (`:day`), or `:none` for a lifetime balance. Hard limits block new growth, soft limits allow overages and emit alerts, and monitor mode records usage silently. Changing an account's profile preserves its recorded usage. For example, if an account uses 160,000 units under a temporary 250,000 limit, expiring that override reveals a permanent 150,000 limit above a 100,000 profile limit and blocks further growth until the period resets or an operator raises the limit.

## Operating the controls

Open Account profiles under Configuration in the admin area (`/admin/account-profiles`). Search the operation inventory, then select an installation, profile, or account target. The group and interface (REST API and MCP) controls also apply to future operations added to that group or interface. Use the editor for temporary values, assignments, and profile lifecycle changes. Each account detail page also links directly to that account's controls. Account members can open Profile and usage at `/dashboard/accounts/:account_slug/profile` even when external API and MCP access are off.

Every mutation uses a two-step preview and apply flow. Review the affected accounts, effective values, fallback values, locks, and warnings in the preview response. Keep the returned `token` and submit the exact same command with that token to apply it. A stale preview returns HTTP 409, so generate and review a fresh preview before retrying. Use the same operator and credential for both steps. Writes require a live superadmin outside impersonation.

| Operator action | REST under `/api/v1/admin/account-profiles` | Admin MCP tool |
| --- | --- | --- |
| Inspect, search, or list | POST `/query` with the query object | `query_account_profiles` with `query` |
| Preview a change or assignment | POST `/preview` with the command | `preview_account_profile_change` with `command` |
| Confirm | POST `/apply` with command fields and `token` | `apply_account_profile_change` with `command` and `token` |

Use an installation admin API key with `api:read` for queries and `api:write` for preview and apply. Admin MCP requires the separate admin server and a matching `mcp:read` or `mcp:write` grant. Enable the default admin server by setting `admin_server: GoodBase.MCP.DefaultAdminServer` under `config :goodbase, GoodBase.MCP`. Custom MCP servers can mount `GoodBase.MCP.AdminTools.AccountProfiles` on the admin server and `GoodBase.MCP.Tools.AccountProfiles` on the account server. The CLI provides `admin-profiles query|preview|apply --body @request.json` and `account-profile show|usage|openapi`.

The admin UI, REST endpoints, and MCP tools share these `action` names. Pass `page` and `page_size` for queries, and `page` for preview pages of 50 diffs. A query returns `items` and `total`.

| Area | Queries | Commands |
| --- | --- | --- |
| Profiles | `list`, `inspect` | `create`, `edit`, `reset`, `duplicate`, `archive`, `restore`, `recover`, `delete` |
| Assignment | `list_assignments` | `assign`, `bulk_assign`, `clear_assignment` |
| Exposure | `list_operations`, `inspect_sources` | `mark_reviewed`, `set_global`, `reset_global`, `set_group`, `set_operation`, `reset_policy` |
| Exceptions | `list_overrides` | `set_permanent`, `set_temporary`, `replace_temporary`, `cancel_temporary`, `reset_override` |
| Controls | `inspect_history`, `read_alert_policy` | `update_alert_policy` |

Pass `key` for the exact registered policy key, `value` for the raw JSON value, and `profile_id` or `account_id` to pick the target. Omitting both `profile_id` and `account_id` targets the installation. For assignments, pass the destination `profile_id` and either one `account_id` or a list of `account_ids`. Omitting `retain_keys` keeps all account exceptions, passing `[]` clears all exceptions, and passing a list keeps only those keys. For custom profile edits, omitting `values` keeps existing settings, passing a map replaces all values, and passing `{}` clears them. Only assignment commands accept `account_ids`. Mark operations reviewed at installation scope, and supply `replacement_id` when deleting an assigned custom profile.

For example, to pause the default `whoami` tool for one account, replace the example `account_id` and `expires_at` values and preview this command:

```json
{
  "action": "set_temporary",
  "account_id": "a5561071-1c6c-42ac-b3ae-c90ac469ca5d",
  "key": "mcp.operation.whoami",
  "value": "deny",
  "reason": "Scheduled maintenance",
  "internal": true,
  "expires_at": "2030-06-01T09:00:00-04:00"
}
```

An active temporary exception requires `replace_temporary` or `cancel_temporary` before you can replace or clear it. Internal exceptions still affect the enforced value, while member reads omit their expiration dates, reasons, audit history, and policy sources. In the release configuration example earlier on this page, `mcp.operation.whoami` is locked to `"deny"`, so an account exception cannot reopen it while that lock stays active.

| Account read | REST under `/api/v1/account` | Account MCP |
| --- | --- | --- |
| Effective values | GET `/profile` | `read_effective_profile` |
| Visible expiry dates | GET `/profile?action=list_visible_expirations` | `list_visible_expirations` |
| Current usage | GET `/usage` | `read_usage` |
| Previous periods | GET `/usage?action=read_usage_history` | `read_usage_history` |
| Available REST operations | GET `/openapi` | Use the REST credential |

Authenticated account reads return `cache-control: private, no-store` headers. The canonical `/api/v1/openapi` document stays complete for code generation. Each authorized REST or MCP dispatch consumes one unit of `usage.api` or `usage.mcp`, including separate retries. Profile inspection, usage inspection, account OpenAPI reads, and operator management routes are exempt from metering. Generic plugin read and action routes have their own endpoint controls, and existing plugin permissions still apply.

## Alerts

Configure alerts with `update_alert_policy` using a JSON value such as `{"thresholds":[80,100],"reminders":[86400,3600],"recipients":["admins"],"expiration":true,"assignment":true,"blocked":true}`. The nearest applicable layer supplies the entire alert policy. Thresholds are percentages from 1 through 100, and reminders are positive integers in seconds before expiry. No thresholds, reminders, or optional events are enabled by default. The default recipient group is `admins`, which notifies unlocked members holding `members:invite`. Other valid groups are `members` and `operators`. Orphan profile alerts go only to `operators`. Notifications default to immediate in-app delivery with email off, subject to each recipient's notification preferences.

The PgFlow job `account_profile_alerts` runs every minute where `pg_cron` is available. Without `pg_cron`, schedule `GoodBase.AccountProfiles.Alerts.Job.run/0` externally. After an outage, run it again to drain pending events. Expired exceptions produce only eligible expiry notices, and internal exceptions produce no reminders. Delivery identities prevent duplicate notifications across retries. Usage alert processing skips past periods and events recorded under old limits.
