# Read CDC execution summaries through Routines

Select and register [CDC](README.md), install the [Routines plugin](https://github.com/agoodway/goodbase-plugin-routines), and run the umbrella migrations. Keep the ordinary CDC trigger and worker setup from [CDC workflows](triggers.md). Neither app registers the other, and the default Routines MCP server has no summary tools.

In `app/config/user_app.exs`, register `GoodBase.Routines.Permissions` under `:extra_permission_features` alongside any existing entries, and register the summary provider. To expose summaries over MCP, register the component under its own key as well:

```elixir
config :goodbase, :extra_permission_features, routines: GoodBase.Routines.Permissions
config :goodbase_routines, :summary_provider, GoodBase.CDC.Triggers.Access
config :goodbase, :extra_mcp_components, routine_summaries: GoodBase.Routines.MCP.SummaryTools
```

The registered component also mounts alongside a custom MCP server. Omit `:extra_mcp_components` if you want Elixir-only access. Remove the provider and component configuration if you remove CDC. Remove the Routines configuration and permission feature if you remove Routines. Neither app depends on the other in its Mix dependencies.

## Rule and caller policy

Rules are private by default. For an existing rule, bump the version and add `visibility: :account, expose: [:status, :attempt]` to share summaries with authorized account members. Use `visibility: :owner` to limit visibility to the exact delegated user and membership. The account owner, the grantor, and the service-account creator receive no special access, and a service grant has no human owner. Use `:account` visibility only when the existence of each execution is safe to disclose.

Every read requires a current human membership, `routines:view`, the rule permission, and a passing `cdc_authorized?/2` check on the retained input. The target should verify current resource access for the reader. The stored rule fingerprint must match the deployed rule and target, so changing a declaration can hide historical executions. The provider reloads the user and membership inside the permission transaction and filters rule permissions and owner identity before checking individual resources. The partial index on account and rule covers intents with retained input. Plan for index creation on large histories before enabling MCP. The trigger poller clears settled inputs 24 hours after the source commit. Unresolved investigations remain visible while their inputs stay retained. Missing input, private rules, and empty exposure lists hide an execution completely.

## Read interface

- `GoodBase.Routines.Summaries.list(scope, limit: 20)` returns `{:ok, rows}`. The MCP `list_run_summaries` tool returns a `summaries` array. Both default to 50 rows and accept 1 through 100. Filtering runs before the limit applies, and neither returns a total count.
- `GoodBase.Routines.Summaries.fetch(scope, execution_id)` returns `{:ok, row}` or `{:error, :not_found}`. The MCP `get_run_summary` tool accepts `execution_id`. Hidden, malformed, and missing IDs return the same tool error.
- Both MCP tools require the MCP read scope. Returned rows contain the CDC execution UUID and only the declared fields from `status`, `attempt`, and `rule`. Goodbase never exposes the PgFlow run ID, input, output, step state, error text, or replay capability. CDC runs stay outside the Routines account flow registry.

The summary provider runs as trusted authorization code. Any custom replacement must enforce every reader and resource check on both paths before pagination. Removing the provider makes summary lists unavailable and makes detail lookups return `:not_found`.
