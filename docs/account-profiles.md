# Account profiles

A superadmin can restrict one API operation without changing its MCP equivalent, or restrict a tool without changing REST. A grant still needs the caller's existing permissions, scopes and plugin access. Keep operator recovery, identity, billing, rollout flags, personal preferences and rate limits separate.

With no configuration, ordinary access checks remain in force and the two built-in counters have unlimited capacity. An account follows the installation default until explicitly assigned. Clearing an assignment resumes that behavior. With no default, only installation and account values apply.

## Configure a release

Put product configuration in `app/config/user_app.exs`. Use the exact keys shown by `list_operations`. The example assumes the running account MCP server includes `whoami`.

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

Managed profiles take values from the file. Customizable profiles keep operator changes separately so a reset can reveal the file values. Create a custom profile in Postgres with `{"action":"create","key":"trial","label":"Trial","values":{"usage.mcp":500}}`. Duplicate a profile to copy its values without account exceptions. A stable key survives label changes.

Resolution stops at the first applicable layer.

1. Configuration locks
2. Active temporary account override
3. Permanent account override
4. Profile administrator value
5. Profile file value
6. Global administrator value
7. Installation file value
8. Built-in default

Within each layer, `api.operation.ID` precedes `api.group.GROUP`, then `api`. MCP uses the same pattern with `mcp`. The strongest applicable lock wins. Access values are `allow`, `read_only` and `deny`. Read-only uses declared access scopes. New operations inherit their group or surface policy and require review. Reset removes a value. False, zero and `"unlimited"` are explicit values. At the exact expiry instant, the lower layer applies even if workers are offline.

## Monthly provider limits

Use a separate setting for each dimension. This example allows up to $100 per account each UTC month, with lower limits on individual categories.

```elixir
%{"spending.monthly.total" => 100_000_000_000,
  "spending.monthly.category.agent" => 75_000_000_000,
  "spending.monthly.category.support" => 20_000_000_000,
  "spending.monthly.category.search" => 15_000_000_000,
  "spending.monthly.category.other" => "unlimited"}
```

Place these keys in a profile's `values` map. Each accepts an integer from 0 through 9,007,199,254,740,991 USD nanodollars or the exact string `"unlimited"`. One dollar is 1,000,000,000 nanodollars. Omit a key to inherit. Zero blocks even a metered call with a zero quoted price. Product categories use the same prefix and a registered slug. Locks and overrides apply to the exact key. The total and category are independent, and both apply alongside mandatory Spending controls.

Only operators can edit these profile settings. Ordinary profile and expiration reads omit financial overrides. Account reporting requires live `spending:view`. Enable account threshold notices with `"spending_thresholds" => true` in the `"alerts"` map. Financial thresholds and expiry notices use the separate `account_profiles:spending` notification kind. Deferred delivery and inbox reads recheck `spending:view` so a member who loses access stops receiving those notices. Profile rollups attribute each call to the profile at reservation. Limits apply separately to each account, including accounts on the implicit default.

For an existing ledger, complete the [spending migration and verification](spending.md#upgrade-an-active-ledger) before activating limits. Preview reductions against existing exposure. A lower limit preserves prior liabilities and can block subsequent dispatch.

## System profile assignments

Trusted internal apps (such as billing) can move an account between active profiles without a superadmin preview by calling `GoodBase.AccountProfiles.assign_system/3` or `GoodBase.AccountProfiles.clear_system_assignment/2`:

```elixir
GoodBase.AccountProfiles.assign_system(account.id, "team",
  actor: {:system, "payments"},
  reason: "stripe subscription sub_123 active",
  metadata: %{"subscription_id" => "sub_123"}
)
```

Both functions require a `{:system, name}` or `{:service, name}` actor (never a user scope) and a non-empty `reason`, compose inside an enclosing `GoodBase.Repo.transaction/2` under the policy writer lock, no-op silently when the account is already in the requested state, and never remove or modify operator locks or account overrides. Every actual change records a history entry visible in `/admin/account-profiles`, emits the assignment outbox event, writes an audit entry, and invalidates any in-flight operator preview for that account. These functions are Elixir-only and are not exposed over REST or MCP.

## Deploy and recover

1. Back up the database and save the previous release configuration. Run `bin/goodbase eval "GoodBase.Release.migrate()"`. Deploy readers that enforce policy on **every** node before activating restrictions. Node restarts and shutdown never reconcile files.
2. From the intended running release, run `bin/goodbase rpc 'IO.inspect(GoodBase.AccountProfiles.Reconciler.dry_run(), limit: :infinity)'`. Review the before and after values and generation. Ensure the expected providers are installed.
3. Run `bin/goodbase rpc 'IO.inspect(GoodBase.AccountProfiles.Reconciler.apply(0))'` with the generation you reviewed in place of 0. A stale generation requires a new diff. Start with an unassigned profile and a single canary account. Check both interfaces with existing credentials, the usage balance and operator access before broad assignment.
4. To retire a default, provide a replacement. Existing implicit users are pinned to the retiring profile. Removed profiles retain the last snapshot as orphans. Reassign those accounts, recover the orphan as custom, or restore the definition after review using `Reconciler.apply(generation, Keyword.put(Config.configured(), :reviewed, ["standard"]))` with both modules under `GoodBase.AccountProfiles`. Archived and orphaned profiles reject new assignments. Deleting an assigned custom profile requires a replacement ID.
5. For rollback, drain incompatible writers, deploy the prior file on an enforcement-capable release, dry-run and apply against the current generation. Review orphan restorations and any explicit assignments separately. Keep the tables, receipts and audit history. Confirm both surfaces and check notification delivery after worker recovery. Never serve restricted accounts from a release that lacks enforcement.

## Product definitions and usage

Register providers by keyword so optional apps can add their own definitions.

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

Resource providers implement both `count/1` for a single account and `counts/1` for profile previews and applies. For each batch of up to 500 IDs, group the query by account ID and return a map of IDs to counts. Missing IDs count as zero. Resource and concurrent meters always use a lifetime window.

Use `GoodBase.Usage.consume(account_id, "exports", 1, export_id)` for an idempotent debit. An event ID belongs to one account and key across all periods. Reserve before work, then call `commit(receipt, actual_units)` or `cancel(receipt)`. Pending reservations expire after 15 minutes. Concurrent work holds a reservation until release. Use `Usage.mutate(account_id, "invoices", fn -> Repo.insert(changeset) end)` on every resource write path and `Usage.recount/2` to repair recorded totals. Resource writes must use the same repo and transaction.

Periods use UTC calendar months or days, or `:none` for a lifetime balance. Hard limits block new growth. Soft limits allow overages with alerts. Monitor mode records usage silently. A profile change preserves usage. For example, after spending 160,000 against a temporary 250,000 limit, expiration reveals the permanent 150,000 limit above a 100,000 profile. Further growth is blocked until reset or a limit increase.

## Operating the controls

Open **Admin → Configuration → Account profiles** at `/admin/account-profiles`. Search the operation inventory, then choose an installation, profile or account target. The group and surface buttons include future operations. Use the editor for temporary values, assignments and lifecycle changes. The account detail page also links to that account's controls. Members can read **Profile and usage** at `/dashboard/accounts/:account_slug/profile` even if external access is off.

Every mutation goes through preview and apply. Review the affected accounts, effective values, fallback, locks and warnings. Keep the token and send the same command with that token. A stale preview returns HTTP 409. Review a fresh preview before retrying. Use the same operator and credential for both steps. A write needs a current superadmin outside impersonation.

| Operator action | REST under `/api/v1/admin/account-profiles` | Admin MCP tool |
| --- | --- | --- |
| Inspect, search or list | POST `/query` with the query object | `query_account_profiles` with `query` |
| Preview a change or assignment | POST `/preview` with the command | `preview_account_profile_change` with `command` |
| Confirm | POST `/apply` with command fields and `token` | `apply_account_profile_change` with `command` and `token` |

Use an installation admin API key with `api:read` for queries and `api:write` for both change steps. Admin MCP needs the separate admin server and corresponding `mcp:read` or `mcp:write` grant. Configure `admin_server: GoodBase.MCP.DefaultAdminServer` under `GoodBase.MCP` to enable it. Custom servers can mount `GoodBase.MCP.AdminTools.AccountProfiles` on the admin server and `GoodBase.MCP.Tools.AccountProfiles` on the account server. The CLI provides `admin-profiles query|preview|apply --body @request.json` and `account-profile show|usage|openapi`.

The editor, query tabs and both external adapters share these `action` names. Use `page` and `page_size` for queries, and `page` for preview pages of 50 diffs. A query returns `items` and `total`.

| Area | Queries | Commands |
| --- | --- | --- |
| Profiles | list, inspect | create, edit, reset, duplicate, archive, restore, recover, delete |
| Assignment | list_assignments | assign, bulk_assign, clear_assignment |
| Exposure | list_operations, inspect_sources | mark_reviewed, set_global, reset_global, set_group, set_operation, reset_policy |
| Exceptions | list_overrides | set_permanent, set_temporary, replace_temporary, cancel_temporary, reset_override |
| Controls | inspect_history, read_alert_policy | update_alert_policy |

Use `key` for the exact registered policy key, `value` for the raw JSON value and `profile_id` or `account_id` to select the target. Omitting both targets an installation control. For assignment, supply the destination `profile_id` and one `account_id` or a list of `account_ids`. Omitting `retain_keys` preserves all exceptions. An empty array clears all and a list keeps just those keys. For custom profile edits, omit `values` to preserve existing settings. A supplied map replaces all values, and `{}` clears them. Only assignment commands accept `account_ids`. Mark operations reviewed at installation scope. Use `replacement_id` on deletion.

For example, to pause the default identity tool for one account, replace the example ID and expiry and preview this command.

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

An active temporary exception requires explicit replacement or cancellation. Internal exceptions still affect the enforced value. Member reads omit their expiration details, reasons, audit history and policy sources. The example file above locks this tool, so an exception cannot reopen it while that lock is active.

| Account read | REST under `/api/v1/account` | Account MCP |
| --- | --- | --- |
| Effective values | GET `/profile` | read_effective_profile |
| Visible expiry dates | GET `/profile?action=list_visible_expirations` | list_visible_expirations |
| Current usage | GET `/usage` | read_usage |
| Previous periods | GET `/usage?action=read_usage_history` | read_usage_history |
| Available REST operations | GET `/openapi` | Use the REST credential |

Authenticated account documents and reads are private and uncached. The canonical `/api/v1/openapi` remains complete for code generation. Authorized dispatch consumes one unit of `usage.api` or `usage.mcp`, including separate retries. Profile inspection, usage inspection, account documentation and operator management are exempt. Generic plugin read and action routes have separate endpoint controls. Existing plugin permissions still apply.

## Alerts

Use `update_alert_policy` with a JSON value such as `{"thresholds":[80,100],"reminders":[86400,3600],"recipients":["admins"],"expiration":true,"assignment":true,"blocked":true}`. The nearest applicable layer supplies the entire policy. Thresholds are percentages and reminders are seconds before expiry. No thresholds, reminders or optional events are enabled by default. The default group is admins with the members invitation permission. Other groups are `members` and `operators`. Orphan alerts go only to operators. The default channel is immediate in-app delivery, with email off. Recipient preferences apply.

The PgFlow job `account_profile_alerts` runs every minute where pg_cron is available. Otherwise schedule `GoodBase.AccountProfiles.Alerts.Job.run()` externally. After an outage, run it again to drain pending events. Expired exceptions produce only eligible expiry notices and internal exceptions produce no reminders. Delivery identities prevent duplicates across retries. Usage alert processing skips old periods and changed limits.
