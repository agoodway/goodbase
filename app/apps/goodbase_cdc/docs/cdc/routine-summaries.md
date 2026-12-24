# Read CDC execution summaries through Routines

Select and register [CDC](../../README.md), install the [Routines plugin](https://github.com/agoodway/goodbase-plugin-routines) and run the umbrella migrations. Keep the ordinary CDC
trigger and worker setup in [CDC workflows](../../TRIGGERS.md). Neither app registers the
other. The default Routines MCP server has no summary tools.

In product configuration, add `GoodBase.Routines.Permissions` to the existing
authorization features and register the provider. To serve summaries over MCP,
register the component under its own key. Merge the feature into your existing
list.

```elixir
config :goodbase, GoodBase.Authorization, features: [GoodBase.Routines.Permissions]
config :goodbase_routines, :summary_provider, GoodBase.CDC.Triggers.Access
config :goodbase, :extra_mcp_components, routine_summaries: GoodBase.Routines.MCP.SummaryTools
```

The registered component also mounts alongside a custom server. Leave it out
for Elixir-only access. Remove the provider and
component configuration when removing CDC. Remove Routines configuration and
permissions when removing Routines. Neither app needs the other in its Mix deps.

## Rule and caller policy

Rules default to private. For an existing rule, choose a new version and add
`visibility: :account, expose: [:status, :attempt]` to share with authorized
account members. Use `:owner` for the exact delegated user and membership.
The account owner, grantor and service-account creator get no special access.
A service grant has no human owner. Use account visibility only when the
existence of each execution is safe to disclose.

Every read requires a current human membership, `routines:view`, the rule
permission and a successful target `cdc_authorized?/2` check on the retained
input. The target should check current resource access for the reader.
The stored rule fingerprint must match the deployed rule and target. Changing
the declaration can hide historical executions. The provider reloads the user and membership inside the permission transaction and filters rule permissions and owner identity before checking individual resources. The partial index on account and rule covers intents with retained input. Plan for index creation on large histories before enabling MCP. Settled inputs are removed by the poller after 24 hours. Unresolved investigations can remain visible while their inputs are retained. Missing input, private rules
and empty exposure lists hide the execution entirely.

## Read interface

- `GoodBase.Routines.Summaries.list(scope, limit: 20)` returns `{:ok, rows}`.
  MCP `list_run_summaries` returns a `summaries` array. Both default to 50
  and accept 1 through 100. Filtering precedes the limit. No total is returned.
- `GoodBase.Routines.Summaries.fetch(scope, execution_id)` returns
  `{:ok, row}` or `{:error, :not_found}`. MCP `get_run_summary` takes
  `execution_id`. Hidden, malformed and missing IDs give the same tool error.
- Both tools require MCP read scope. Rows contain the CDC execution UUID and
  only selected fields from `status`, `attempt` and `rule`. No PgFlow run ID,
  input, output, step state, error text or replay capability is exposed.
  CDC runs stay outside the Routines account flow registry.

The provider is trusted authorization code. A replacement must enforce all
reader and resource checks on both paths before pagination. Removing the
provider makes lists unavailable and detail lookups return not found.
