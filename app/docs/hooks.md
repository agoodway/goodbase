# Declaring a hook in a downstream app

A source describes data your domain explicitly passes to a hook. A provider
registers handlers. Both can live in an ordinary umbrella app that depends on
`:goodbase`. Neither needs a plugin package or account activation.

For example, put these modules under `apps/my_app/lib/my_app/`. This hook sets
a default for a new workspace before an account exists.

```elixir
defmodule MyApp.WorkspaceDefaults do
  @behaviour GoodBase.Hooks.Source
  alias GoodBase.Hooks.Definition

  def hooks do
    [
      %Definition{
        key: "workspace.defaults",
        kind: :filter,
        version: 1,
        scope: :installation,
        input: %{"time_zone" => :string},
        writable: ["time_zone"]
      }
    ]
  end
end

defmodule MyApp.Region do
  @behaviour GoodBase.Hooks.Provider
  @behaviour GoodBase.Hooks.Callback
  alias GoodBase.Hooks.Handler

  def handlers do
    [
      %Handler{
        key: "workspace.defaults",
        kind: :filter,
        version: 1,
        id: "region.time_zone",
        callback: __MODULE__
      }
    ]
  end

  def call(_invocation, %{"time_zone" => "Etc/UTC"}), do: {:ok, %{"time_zone" => "Europe/Paris"}}
  def call(_invocation, _data), do: {:ok, %{}}
end
```

Register each role in `config/user_app.exs` and restart the application.

```elixir
config :goodbase, GoodBase.Hooks,
  sources: [MyApp.WorkspaceDefaults],
  providers: [MyApp.Region]
```

Named entries in `:extra_hook_sources` and `:extra_hook_providers` accept a
module, a list of modules or `false` to disable an entry. Register a module
only once per role. Goodbase reads all sources before matching handlers at
boot, before Repo starts. Keep both declarations pure.

Application startup validates registrations and publishes a snapshot. In a
standalone task that loads configuration without starting `:goodbase`, the
first discovery or dispatch call validates and caches the same snapshot.
Invalid registrations raise before any handler runs.

Call the hook from the domain after authorizing the operation.

```elixir
alias GoodBase.Hooks

ctx = Hooks.Context.installation!(nil)
Hooks.filter(ctx, "workspace.defaults", %{"time_zone" => "Etc/UTC"})
# => {:ok, %{"time_zone" => "Europe/Paris"}}
```

Validate the returned time zone before saving it. The schema checks the
string type. The domain decides which time zones it supports. An empty
provider list leaves the input unchanged. Each handler sees the previous
handler's changes, in ascending priority order with stable identity ties.

## Choosing a contract

Use `Hooks.Context.account!(scope)` for account hooks. Pass the authorized
scope separately from the string-keyed data. Project only fields every
consumer may read. Keep hook keys and handler IDs stable. Coordinate a new
version across handlers for incompatible changes, or introduce another key
if both versions must coexist.

| Call | Successful callback | Result without handlers |
| --- | --- | --- |
| `check/3` | `:ok` to continue | `:ok` |
| `filter/3` | `{:ok, patch}` limited to writable fields | `{:ok, input}` |
| `contribute/3` | `{:ok, items}` matching the output schema | `{:ok, []}` |
| `resolve/4` | `{:ok, result}` from one override | Calls the zero-argument default once |
| `action/3` | `:ok` after transactional work | `:ok` inside a managed transaction |
| `emit/3` | Delivery stages selected targets | `:ok` inside a managed transaction, including when there are no targets |

Synchronous callbacks run in the caller. Keep checks, filters, contributions
and resolvers free of side effects. Return `{:error, reason}` to veto. Map
hook errors to approved domain errors before returning them to clients.

Run actions and emit inside `GoodBase.Repo.transact/2` and propagate errors
to roll back. With `Repo.transaction/2`, explicitly call `Repo.rollback/1`.
Emit requires a delivery adapter for observers or account audiences. A
successful emit confirms staging only. Use the [core transport](../../docs/hooks-delivery.md)
for post-commit PubSub signals or durable PgFlow jobs.

Use `Hooks.list/0`, `Hooks.fetch/1` and `Hooks.handlers/1` for installed
contracts. `Hooks.effective/2` selects host and enabled plugin summaries for
a context. Authorize discovery in the calling domain. The built-in
`accounts.member.invite` check runs after the existing invitation callbacks.
The `accounts.member.invited` event carries only the saved membership and user
IDs. The same projection is available on `accounts.member.locked`,
`accounts.member.unlocked` and `accounts.member.removed`. See the
[account lifecycle](extensibility-domain.md#lifecycle-contracts) for ordering
and transactional retirement actions.

Account template changes stage `templates.saved` or `templates.reset` with
only the template `key`. Resetting a missing override and editing a global
template leave these account events untouched. Both events support live
and durable host observers.

Core sources also cover account creation, provisioning, status changes,
member removal, account and user deletion, and storage upload, confirmation
and deletion. Account storage and membership events accept host and plugin
handlers. Installation storage and the other account lifecycle operations
accept host handlers only. Legacy callbacks remain in their original order.
Boot rejects overlapping callback registrations before publishing the catalog.
Existing scope loaders and policies continue to run. Register each callback
through a single path.

## Extending core behavior

| Hook | What a provider can do |
| --- | --- |
| `accounts.scope.installation` and `accounts.scope.account` | Add string assigns after the legacy loaders. Read them with `Scope.get_assign(scope, {ScopeLoader, :account})` or the installation equivalent. Core retains control of identity and permissions. |
| `authorization.policy.check` | A host check may deny an operation after the normal grant check succeeds. |
| `rate_limit.bucket` | A host resolver can return a positive limit and window in milliseconds. A legacy limit resolver reserves this slot. |
| `command_palette.providers` | Return `GoodBaseWeb.CommandPalette.provider_handler(__MODULE__, "orders.search")` from a provider's `handlers/0`. The palette runs provider reads in supervised tasks. |

For installation catalogs, register the trusted entries in `config/user_app.exs`.
For example, a host handler for `views.pages` can return
`{:ok, [%{"id" => "orders"}]}` with this configuration.

```elixir
config :goodbase, GoodBase.CatalogContributions,
  entries: %{"views.pages" => %{"orders" => Shop.OrdersPage}}
```

See [CatalogContributions](../apps/goodbase/lib/goodbase/catalog_contributions.ex)
for the available keys. Boot resolves the IDs and validates contributed
permissions before it checks rule choices. A failed rebuild leaves the last
published runtime in place. Seeds and release post-migration tasks load the
same installation entries. A standalone migration that reads a catalog
must call `GoodBase.CatalogContributions.with_installation!/1` inside the
migration process.

## Account rules

A downstream source can also opt into [account rules](hook-rules.md).
Supply the reviewed choices at boot. Account managers can then change
conditions and enable or disable rules without restarting the application.

## Independently distributed handlers

See [Hex plugins and schema upgrades](plugins.md) for admission, service
policies, activation and delivery handoffs, and release verification.
