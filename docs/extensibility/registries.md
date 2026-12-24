# Views, commands and installation services

Put these registrations in your application's `config/user_app.exs`. Optional
apps can register keyed entries under the matching `:extra_*` keys. Set an
entry to `false` to disable it.

## Installation catalogs

Keep existing registrations, or move selected entries to a host-only
`:contribute` handler. Built-ins where present, named extras, and configured
entries run before native contributions. Account activation cannot change
these lists. The table below omits the `GoodBase.` prefix and writes
`Module[:option]` for options under `:goodbase`.

| Existing config under `:goodbase` | Retained reader | Hook key and conflicts |
| --- | --- | --- |
| `Views[:pages]`, `:extra_view_pages` | `Views.Catalog.pages/0` | `views.pages` rejects duplicate page keys. |
| `Settings[:sources]`, `:extra_settings_sources` | `Settings.Catalog.sources/0` | `settings.sources` rejects duplicate setting keys. |
| `FeatureFlags[:sources]`, `:extra_feature_flag_sources` | `FeatureFlags.Catalog.sources/0` | `feature_flags.sources` rejects duplicate source keys or flag names. |
| `FeatureFlags[:group_sources]`, `:extra_feature_flag_group_sources` | `FeatureFlags.GroupCatalog.sources/0` | `feature_flags.groups` validates group keys and matchers. |
| `Auth[:methods]`, `:extra_auth_methods` | `Auth.Catalog.methods/0` | `auth.methods` validates login keys, labels, and renderers before generating settings. |
| `Storage[:uploaders]`, `:extra_storage_uploaders` | `Storage.Catalog.uploaders/0` | `storage.uploaders` rejects duplicate uploader keys. |

The same procedure applies to [permissions and roles](domain.md#migrating-account-registrations)
and [notifications and templates](platform.md#installation-catalogs).

1. Map stable string IDs to trusted modules, or to role templates for default
   roles, under `GoodBase.CatalogContributions`. For example, to move `orders`
   from the named page example below, use this config in its place:

   ```elixir
   config :goodbase, :extra_view_pages, orders: false
   config :goodbase, GoodBase.CatalogContributions,
     entries: %{"views.pages" => %{"orders" => MyApp.OrdersPage}}
   config :goodbase, GoodBase.Hooks, providers: [MyApp.Pages]
   ```

2. Have the [provider](hooks.md) declare a version 1 `views.pages` contribution.
   Its callback receives `%{}` and returns `{:ok, [%{"id" => "orders"}]}`.
   The map alone adds nothing. Remove any matching primary registration.
3. Restart the application. Boot collects contributions once, validates domain
   catalogs before rule choices, and publishes only a successful snapshot.
   Unknown IDs, duplicate resolved entries, and overlaps with legacy or earlier
   contributions fail validation. For module entries, an identical module or a
   shared `key/0` value can trigger `overlaps legacy slot` or
   `overlaps contribution slot`. Declare wrapped callbacks in `Handler.legacy`
   so the host can detect a bridge even when it returns a different module. For
   the six rows above, those callbacks are `key`, `settings`, `flags`, `groups`,
   `key`, and `key`. Permission features use `permissions`, and role templates
   are plain values. Built-in and domain checks still apply.

In standalone migrations, wrap catalog reads in
`GoodBase.CatalogContributions.with_installation!/1` inside the migration
process.

## Saved views and commands

```elixir
config :goodbase, :extra_view_pages, orders: MyApp.OrdersPage
config :goodbase, GoodBase.Views, personal_limit: 50, account_limit: 100
config :goodbase_web, :extra_command_palette_providers, orders: MyAppWeb.OrderCommands
config :goodbase_web, :command_palette, enabled: true, min_search_length: 2, max_per_group: 8
```

View page keys can include digits, underscores, and colons after the first
letter. Sorts can use dotted fields such as `customer.name.asc`. A page with
`permission: nil` still requires active account membership, and shared view
changes still require `views:manage`. A command palette provider can return a
`%GoodBaseWeb.CommandPalette.Command{id: "copy", title: "Copy", js_event: "orders:copy", js_detail: %{id: order.id}}`.
Listen for `phx:orders:copy` in your app's JavaScript. Because browser events
are public to that browser, recheck permissions on every server operation.

For provider migration and overlap errors, see the
[command palette](web.md#command-palette).

## Cache inspection

```elixir
config :goodbase, :extra_app_namespaces,
  orders: [[id: "orders", label: "Orders", match: :order, redact_values?: true]]

config :goodbase, GoodBase.Caches,
  caches: [[id: "prices", name: "Prices", kind: :custom,
            module: MyApp.PricesAdapter, clearable?: false]]
```

Implement `GoodBase.Caches.Adapter` with `info/0`, bounded `keys/1`, and
`fetch/1`. Add `delete/1`, `clear_namespace/1`, and `flush/0` for clearable
caches, and `reload/0` for reloadable caches. Custom adapters report local
data, while Goodbase handles superadmin checks and value sanitization.

## Settings and rate limits

A `GoodBase.Settings.Source` may expose `header_action_component/0` returning
`{MyAppWeb.SettingsActions, :panel}`. The component receives `assigns.source`.
Settings support multiline `:textarea`, bounded `:float`, `:json` for JSON
objects and arrays, and `:secret`. Secret fields and fields with `redact: true`
hide existing values, leave a blank submission unchanged, and mask audit and
cache previews. Resetting a setting removes its override. Goodbase stores
overrides as unencrypted JSON in PostgreSQL, so keep credentials in environment
variables and add sensitive input names to Phoenix's parameter filters.

```elixir
config :goodbase, GoodBase.RateLimit,
  buckets: [exports: [limit: 10, window_seconds: 60, label: "Exports"]],
  limit_resolver: {MyApp.Plans, :resolve}
```

Custom buckets appear under rate limiting in admin settings unless you set
`configurable: false`. Return `:default` or `{:ok, {limit, window_ms}}` from
`resolve(bucket, identifier, context)`. Pass `context:` to `RateLimit.check/3`,
or the resolver receives the keyword options as a map. A disabled bucket stays
disabled.

To replace `GoodBase.RateLimit[:limit_resolver]`, keep calling
`RateLimit.check/3` and remove the configured `{module, function}` pair when
you add the single host resolver for `rate_limit.bucket`. Boot and resolution
reject a second path with `conflicts with limit_resolver`, and two native host
overrides fail with `multiple overrides`. The installation hook receives only
the string bucket name and the default `limit` and `window_ms`. Return
`{:ok, %{"limit" => limit, "window_ms" => ms}}` with positive integers.
Invalid native results raise. Keep the configured pair for decisions that need
private identifiers or context. Bucket definitions stay in `:buckets`.

## Storage

```elixir
config :goodbase, GoodBase.Storage,
  custom_backends: %{"archive" => MyApp.Archive},
  provider: "archive",
  hooks: [MyApp.StorageQuota]
```

Implement `GoodBase.Storage.Backend` for custom storage providers. Supply
`head/2` for direct upload confirmation without reading the whole object. Keep
old providers registered while stored files still reference them. Uploaders can
override `__storage/0`, `bucket/0`, `bucket/1`, and `asset_host/0`. An uploader
without a permission refuses service accounts unless it returns `true` from
`service_account_upload?/0` or `service_account_read?/0`.

Register `GoodBase.Storage.Lifecycle` modules under `:extra_storage_hooks` or
`hooks:`. Return `{:error, reason}` from `before_upload(scope, uploader, attrs)`
to veto an upload. The `attrs` map includes the filename, content type, and
byte size; direct upload sizes come from the client until confirmation. Use
`after_confirm(scope, file)` and `after_delete(scope, file)` to enqueue work
inside the database transaction. Unscoped uploads may pass a `nil` scope.

### Storage lifecycle migration

`GoodBase.Storage[:hooks]` and `:extra_storage_hooks` still run in named, then
configured, order. Repeated legacy entries still run, skipping callbacks that a
module does not export. `GoodBase.Storage.Lifecycle.run/2` runs only these
legacy callbacks. The upload and write paths call `check_upload/4` and
`after_write/3` to run legacy callbacks before the matching native hook.

| Callback | Account hook | Installation hook | Native fields |
| --- | --- | --- | --- |
| `before_upload` | `storage.account.before_upload` | `storage.installation.before_upload` | Check with `uploader` and `byte_size` before presigning or writing |
| `after_confirm` | `storage.account.after_confirm` | `storage.installation.after_confirm` | Action with `uploader` and `file_id` |
| `after_delete` | `storage.account.after_delete` | `storage.installation.after_delete` | Action with `uploader` and `file_id` |

Native dispatch requires the scope's selected account ID to match the
operation's account ID. When both account IDs are `nil`, Goodbase runs
installation handlers. Only account hooks accept plugins. Declare wrapped
callbacks in `Handler.legacy` and remove the old registration at cutover. A
matching exported callback or host ID `storage.<callback>.slot_N` raises
`overlaps storage slot` at boot or dispatch for either scope. Database rollback
cannot undo an object write or revoke an issued URL.
