# Declaring a hook in a downstream app

A source describes the data your domain passes to a hook. A provider registers handlers for that hook. Both modules can live in an ordinary umbrella app that depends on `:goodbase`, without a plugin package or account activation.

Put these modules under `apps/my_app/lib/my_app/`. This example sets a default time zone for a new workspace before an account exists.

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

Register each module in `config/user_app.exs` and restart the application.

```elixir
config :goodbase, GoodBase.Hooks,
  sources: [MyApp.WorkspaceDefaults],
  providers: [MyApp.Region]
```

Named entries in `:extra_hook_sources` and `:extra_hook_providers` accept a module, a list of modules, or `false` to disable an entry. Register each module only once per role. At boot, Goodbase reads all sources before matching handlers, and it runs both steps before `GoodBase.Repo` starts. Keep both declaration callbacks pure.

Application startup validates all registrations and publishes a runtime snapshot. In a standalone task that loads configuration without starting `:goodbase`, the first discovery or dispatch call validates and caches the same snapshot. Invalid registrations raise an error before any handler runs.

Call the hook from your domain after you authorize the operation.

```elixir
alias GoodBase.Hooks

ctx = Hooks.Context.installation!(nil)
Hooks.filter(ctx, "workspace.defaults", %{"time_zone" => "Etc/UTC"})
# => {:ok, %{"time_zone" => "Europe/Paris"}}
```

Validate the returned time zone before saving it. The hook schema checks only that the value is a string, while your domain decides which time zones it supports. An empty provider list leaves the input unchanged. Handlers run in ascending priority order, with stable identity tie-breaking, and each handler sees the previous handler's changes.

## Choosing a contract

Use `Hooks.Context.account!(scope)` for account-scoped hooks. Pass the authorized scope separately from the string-keyed data map, and project only fields that every consumer may read. Keep hook keys and handler IDs stable. Coordinate a new contract version across handlers for incompatible changes, or add a new key if both versions must coexist.

| Call | Successful callback | Result without handlers |
| --- | --- | --- |
| `check/3` | `:ok` to continue | `:ok` |
| `filter/3` | `{:ok, patch}` limited to writable fields | `{:ok, input}` |
| `contribute/3` | `{:ok, items}` matching the output schema | `{:ok, []}` |
| `resolve/4` | `{:ok, result}` from one override | Calls the zero-argument default function once |
| `action/3` | `:ok` after transactional work | `:ok` inside a managed transaction |
| `emit/3` | Delivery stages selected targets | `:ok` inside a managed transaction, even with no targets |

Synchronous callbacks run in the caller process. Keep checks, filters, contributions, and resolvers free of side effects. Return `{:error, reason}` to veto an operation, and map hook errors to approved domain errors before returning them to clients.

Run `action/3` and `emit/3` inside `GoodBase.Repo.transact/2` and propagate errors so the transaction rolls back. Inside `Repo.transaction/2`, call `Repo.rollback/1` when a hook returns an error. `emit/3` requires a delivery adapter when the hook has observers or an account audience. A successful `emit/3` confirms staging only. Use the [core transport](hooks-delivery.md) for post-commit PubSub signals and durable PgFlow jobs.

Use `Hooks.list/0`, `Hooks.fetch/1`, and `Hooks.handlers/1` to inspect installed contracts. `Hooks.effective/2` returns host and enabled plugin handler summaries for a context without running callbacks. Authorize discovery in the calling domain.

The built-in `accounts.member.invite` check runs after the legacy invitation callbacks. The `accounts.member.invited` event carries only `account_user_id` and `user_id`. The `accounts.member.locked`, `accounts.member.unlocked`, and `accounts.member.removed` events carry the same two IDs. See the [account lifecycle](domain.md#lifecycle-contracts) guide for callback order and transactional retirement actions.

Account template changes stage `templates.saved` or `templates.reset` with only the template `key`. Resetting a missing override or editing a global template does not stage these events. Both events support live and durable host observers.

Core sources also cover account creation, provisioning, status changes, member unlocking, member removal, account and user deletion, and storage upload, confirmation, and deletion. Account storage hooks, membership events, `accounts.member.invite`, `accounts.member.unlock`, `accounts.member.delete`, and `accounts.member.cleanup` accept both host and plugin handlers. Installation storage hooks, `accounts.member.retire`, and the remaining account and user lifecycle hooks accept host handlers only. Legacy callbacks stay in their original order, and existing scope loaders and policies continue to run. Boot rejects overlapping callback registrations before publishing the catalog, so register each callback through one path.

## Extending core behavior

| Hook | What a provider can do |
| --- | --- |
| `accounts.scope.installation` and `accounts.scope.account` | Add string assigns after the legacy loaders. Read them with `Scope.get_assign(scope, {ScopeLoader, :account})` or `Scope.get_assign(scope, {ScopeLoader, :installation})`. Core keeps control of identity and permissions. |
| `authorization.policy.check` | Run a host check that can deny an operation after the normal grant check succeeds. |
| `rate_limit.bucket` | Run a host resolver that returns a positive `limit` and `window_ms`. A configured legacy `limit_resolver` reserves this slot. |
| `command_palette.providers` | Return `GoodBaseWeb.CommandPalette.provider_handler(__MODULE__, "orders.search")` from a provider's `handlers/0`. The palette runs provider reads in supervised tasks. |

For installation catalogs, register trusted entries in `config/user_app.exs`. For example, a host handler for `views.pages` can return `{:ok, [%{"id" => "orders"}]}` with this configuration.

```elixir
config :goodbase, GoodBase.CatalogContributions,
  entries: %{"views.pages" => %{"orders" => Shop.OrdersPage}}
```

See [CatalogContributions](../../app/apps/goodbase/lib/goodbase/catalog_contributions.ex) for the supported hook keys. At boot, Goodbase resolves the contributed IDs and validates contributed permissions before it checks rule choices. A failed rebuild leaves the last published runtime in place. Seeds and release post-migration tasks load the same installation entries. A standalone migration that reads a catalog must call `GoodBase.CatalogContributions.with_installation!/1` inside the migration process.

## Account rules

A downstream source can opt into [account rules](hook-rules.md) by adding `:rule` to its `consumers` list. Supply the reviewed choices at boot. Account managers can then change conditions and enable or disable rules without restarting the application.

## Independently distributed handlers

See [Hex plugins and schema upgrades](plugins.md) for package admission, service policies, activation and delivery handoffs, and release verification.
