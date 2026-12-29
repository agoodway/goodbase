# Platform services

## Encryption at rest (vault)

`GoodBase.Vault` encrypts secrets that core, optional apps, plugins, and your app store in the database, such as webhook signing secrets. Every value belongs to a namespace such as `"webhooks.signing_secrets"`. Each namespace has its own keyring with one active key that encrypts and any number of decrypt-only keys kept during a rotation. Values use AES-256-GCM, and each stored value names the key that wrote it. The vault never stores or reads plain text in place of a ciphertext.

Each app declares its namespaces in code. Webhooks declares `"webhooks.signing_secrets"` and requires it when webhooks is enabled. Analytics declares `"analytics.connector_credentials"` for GoodAnalytics connector credentials, and saving a credential without a key raises and stores nothing. To declare your own namespace, see "Encryption at rest" in [platform.md](../extensibility/platform.md#encryption-at-rest).

### Environment variables

Each variable holds a base64-encoded 32-byte key. Generate one with `openssl rand -base64 32`. The vault reads these variables when the app starts:

* `GOODBASE_VAULT_KEY` sets the root key. The vault derives a key for each namespace with HKDF-SHA256, so one variable covers every derived namespace.
* `GOODBASE_VAULT_KEY_PREVIOUS` holds the previous root key during a rotation. Its derived keys decrypt existing values and never encrypt new ones. The vault ignores it while `GOODBASE_VAULT_KEY` is unset.
* `GOODBASE_VAULT_KEY_<NS>` and `GOODBASE_VAULT_KEY_<NS>_PREVIOUS` set a dedicated key for one namespace. Format `<NS>` as the namespace ID in upper case with `.` replaced by `__` and `-` replaced by `_`. For example, `webhooks.signing_secrets` reads `GOODBASE_VAULT_KEY_WEBHOOKS__SIGNING_SECRETS`.

A namespace takes its active key from the first source below that has one:

1. Development and test config under `config :goodbase, GoodBase.Vault, namespaces:`, or an optional app's entry under `config :goodbase, :extra_vault_ciphers`.
2. The namespace's own `GOODBASE_VAULT_KEY_<NS>` variable.
3. The key derived from `GOODBASE_VAULT_KEY`.
4. A custom key source declared on the namespace.

Keys from later sources still decrypt existing values. Setting `GOODBASE_VAULT_KEY_<NS>` on a namespace that already holds data under the derived key makes the dedicated key active while keeping the derived key for reads until you re-encrypt.

`dev.exs` and `test.exs` set fixed keys for the upstream namespaces, so you set no variables locally. Put keys for your own namespaces in `config/user_app.dev.exs` and `config/user_app.test.exs`. List only your own namespaces in those files so the upstream keys stay intact.

### Derived or dedicated keys

Namespaces use a key derived from `GOODBASE_VAULT_KEY` by default. A namespace declared with `key: :dedicated` ignores the derived key and needs its own `GOODBASE_VAULT_KEY_<NS>` variable or a custom key source. Choose `:dedicated` when the namespace must rotate or revoke on its own schedule, or when people or systems holding `GOODBASE_VAULT_KEY` must not read its data. Rotating `GOODBASE_VAULT_KEY` rotates every derived namespace at once.

### Boot

The vault resolves every keyring when the app starts and refuses to start, listing every problem at once, if any of these conditions hold:

* A required namespace has no active key.
* A key variable is set to something other than a base64-encoded 32-byte value.
* A valid key does not match the key that wrote the namespace's data.

Errors and logs name namespaces and environment variables, never key values or plain text. A namespace that is not required may boot with no key. Reading or writing its values then raises `GoodBase.Vault.NoKeyError`.

### Wrong-key check

The `vault_key_checks` table stores, for each namespace, a known value encrypted with each key that has been active. At boot, every configured key must decrypt its own row, and a namespace with rows must have a row matching at least one configured key. A typo in `GOODBASE_VAULT_KEY`, or a new key pointed at a database that already holds data, stops boot instead of writing values that nothing else can read. The vault skips this check when the table does not exist yet, before `mix ecto.migrate`.

When the old key is lost and you accept that its data cannot be read, such as after restoring a database without its key, record the current key as the namespace's key:

```bash
mix goodbase.vault.accept_key webhooks.signing_secrets
```

Values written by the old key stay unreadable. Never generate a new key just to make boot pass. Restore the old key instead.

### Rotating a key

1. Move the current key to the `_PREVIOUS` variable. Copy `GOODBASE_VAULT_KEY` to `GOODBASE_VAULT_KEY_PREVIOUS`, or `GOODBASE_VAULT_KEY_<NS>` to `GOODBASE_VAULT_KEY_<NS>_PREVIOUS`.
2. Generate a new key with `openssl rand -base64 32` and set it on every node.
3. Deploy. New values encrypt with the new key while old values still decrypt.
4. Re-encrypt stored values onto the new key. Run the task until it rewrites nothing:

```bash
bin/goodbase eval "GoodBase.Release.vault_reencrypt()"
bin/goodbase eval 'GoodBase.Release.vault_reencrypt("webhooks.signing_secrets")'
```

With Mix, run `mix goodbase.vault.reencrypt`, or pass `--namespace webhooks.signing_secrets` for a single namespace.

5. Check the value counts per key ID:

```bash
bin/goodbase eval "GoodBase.Release.vault_status()"
```

With Mix, run `mix goodbase.vault.status`. Each namespace must show only its active key and no `:unknown` values.

6. Unset the `_PREVIOUS` variable and deploy again.

If you set a new key without moving the old key to `_PREVIOUS`, the wrong-key check stops boot. Re-encryption and status cover every namespace that declares targets to re-encrypt. Re-encryption walks rows in batches of 500 and overwrites a value only when it has not changed since the read, so it is safe to run while the app serves traffic. It skips values whose key is missing from the keyring and logs how many it found.

### Trust model

Namespaces give each owner its own key and keep one owner's values from decrypting as another's. They are not a security boundary inside the BEAM. Any code running in the release, including every plugin, can call `GoodBase.Vault.decrypt/2` on any namespace. Admit only plugins you trust with every secret the app stores.

## Cache

`GoodBase.Cache` is a shared [Nebulex](https://github.com/elixir-nebulex/nebulex) cache configured with `Nebulex.Adapters.Coherent`. Reads stay in local ETS, and writes or deletes broadcast invalidation events to peer nodes over `GoodBase.PubSub`.

For cache-aside reads, use `GoodBase.Cache.read_through/3` so populating a local cache on a miss does not evict peers. Call `GoodBase.Cache.delete!/1` when the underlying record changes:

```elixir
GoodBase.Cache.read_through({:plan, account_id}, fn -> load_plan(account_id) end,
  ttl: :timer.minutes(5)
)
```

To use a different adapter such as `Nebulex.Adapters.Local` or Redis, set `config :goodbase, GoodBase.Cache, adapter: ...` in `config/user_app.exs`. Superadmins can turn read-through caching on or off with `cache:enabled` at `/admin/settings`, or lock it in the environment with `CACHE_ENABLED`. Turning the cache off flushes every node's local cache. Superadmins can also adjust per-feature TTLs at `/admin/settings`: `cache:feature_flags_ttl_seconds`, `cache:feature_flags_stale_ttl_seconds`, `cache:feature_flags_fail_closed_on_error`, `cache:email_templates_ttl_seconds`, and `cache:oauth_metadata_ttl_seconds`.

Tests run with `bypass_mode: true` so `async: true` tests stay isolated. Tests that exercise caching start a dynamic cache with `bypass_mode: false` and run inside `GoodBase.Cache.with_dynamic_cache/2`.

## Feature flags

A feature flag is a named switch stored in the database. Superadmins manage flags at `/admin/feature-flags` or through the admin MCP server. Your code checks a flag by name, passing the current scope, an account, or a user:

```elixir
if GoodBase.FeatureFlags.enabled?(:new_checkout, socket.assigns.current_scope) do
  # ...
end

# Or inspect why a flag evaluated the way it did:
%{enabled?: enabled?, reason: reason} = GoodBase.FeatureFlags.evaluate(:new_checkout, socket.assigns.current_scope)
```

Flags evaluate in strict precedence order:

1. **User override.** An `allow` or `deny` row in `feature_flag_users` wins first.
2. **Account override.** An `allow` or `deny` row in `feature_flag_accounts` applies next.
3. **Group overrides.** Matching rows in `feature_flag_groups` run next. If multiple groups match, any `deny` beats `allow`.
4. **Global switch.** The `enabled: true` column on `feature_flags` enables the flag for everyone without a denying override.
5. **Percentage rollout.** `:accounts` and `:users` use deterministic SHA-256 bucketing, while `:time` samples randomly on each check. Basis points range from `1` to `9_999`, and `:none` clears the rollout.
6. **Default.** A flag that matches no rule evaluates to `false`.

Without a target, `enabled?(:new_checkout)` applies only the global switch and `:time` rollouts. A flag that does not exist evaluates to `false`, so you can ship the check before creating the flag. Names use lowercase letters, digits, and underscores, must start with a letter, and cannot be renamed. GoodBase writes every scoped superadmin mutation to `GoodBase.Audit` and invalidates the flag across nodes over PubSub.

### Custom targeting groups

GoodBase ships four built-in groups: `superadmins`, `account_owners`, `active_accounts`, and `suspended_accounts`. A user app can register domain-specific groups by implementing `GoodBase.FeatureFlags.GroupSource`:

```elixir
defmodule MyApp.FeatureFlagGroups do
  @behaviour GoodBase.FeatureFlags.GroupSource

  alias GoodBase.FeatureFlags.Group

  @impl true
  def groups do
    [
      %Group{
        key: "enterprise_plan",
        label: "Enterprise plan",
        description: "Accounts on the Enterprise tier",
        match: fn %{account: account} -> account != nil and account.plan == :enterprise end
      }
    ]
  end
end
```

Register it in `config/user_app.exs`:

```elixir
config :goodbase, GoodBase.FeatureFlags,
  group_sources: [MyApp.FeatureFlagGroups]
```

### Managing flags from a terminal or script

An admin API key can do what `/admin/feature-flags` does, through the [admin CLI](../../clients/cli/README.md) or `/api/v1/admin/feature-flags`:

```sh
goodbase feature-flags create new_checkout --description "Redesigned checkout"
goodbase feature-flags override new_checkout on --for-account acme-corp
goodbase feature-flags rollout new_checkout accounts 25
goodbase feature-flags evaluate new_checkout --for-user alice@example.com
```

### Declaring flags in code (optional catalog)

User apps can declare flags in code with descriptions, owners, and sunset dates by implementing `GoodBase.FeatureFlags.Source`:

```elixir
defmodule MyApp.FeatureFlags do
  @behaviour GoodBase.FeatureFlags.Source

  alias GoodBase.FeatureFlags.Definition

  @impl true
  def key, do: "my_app"

  @impl true
  def name, do: "MyApp"

  @impl true
  def flags do
    [
      Definition.new(
        name: :new_checkout,
        description: "Rebuilt multi-step checkout flow",
        owner: "payments-team",
        sunset_on: ~D[2026-09-01]
      )
    ]
  end
end
```

Register it in `config/user_app.exs`:

```elixir
config :goodbase, GoodBase.FeatureFlags,
  sources: [MyApp.FeatureFlags]
```

The catalog is advisory. A declared flag still evaluates to `false` until a superadmin configures and enables it. When at least one source declares flags, `/admin/feature-flags` displays a **Declared in code** panel with one-click setup, marks flags past their `sunset_on` date with warning badges, and tags database-only flags as **Ad-hoc**.

### Cache resilience and operations

GoodBase caches feature flag reads per flag in `GoodBase.Cache` using a soft TTL from `cache:feature_flags_ttl_seconds`, which defaults to `300` seconds with up to 10% jitter in either direction, plus a stale fallback window from `cache:feature_flags_stale_ttl_seconds`, which defaults to `3600` seconds. If Postgres returns a transient error after the soft TTL expires, GoodBase keeps serving the last known snapshot for 15 seconds between retries and emits `[:goodbase, :feature_flags, :load, :error]`.

Cold cache misses raise by default so misconfigurations fail immediately in development and test. Operators who prefer degraded-off behavior in production can enable `cache:feature_flags_fail_closed_on_error` at `/admin/settings` or in `config/user_app.exs`:

```elixir
config :goodbase, GoodBase.FeatureFlags,
  stale_ttl_seconds: 3600,
  fail_closed_on_error: true
```

Call `GoodBase.FeatureFlags.warm_cache/0` in release startup tasks to preload all flags into the local node's cache without broadcasting invalidations. Call `GoodBase.FeatureFlags.flush_cache/0` to evict all feature flag cache entries across the cluster.

In a test, create the flag you need with `GoodBase.FeatureFlags.create_flag(%{name: "new_checkout", enabled: true})`.

## App settings

`GoodBase.Settings` holds installation-wide settings that superadmins change at `/admin/settings` without a deploy. Upstream ships seven setting groups:

* Authentication covers `auth:magic_link_enabled`, `auth:password_enabled`, `auth:registration_enabled`, `auth:require_email_confirmation`, and any registered pluggable login methods.
* Product brand covers `brand:name` and `brand:mark`.
* Debug log covers `debug_log:enabled` and `debug_log:retention_days`.
* Rate limiting covers `rate_limit:enabled`, plus each bucket's limit and window.
* Cache covers `cache:enabled` and per-feature TTL settings.
* OAuth registration covers `oauth:dcr_allow_any_https`.
* File storage covers `storage:enabled`, `storage:provider`, `storage:direct_uploads`, destination fields, size caps, and URL expiry settings.

Each read hits a per-node ETS cache, `GoodBase.Settings.Cache`, and never queries the database, so calling `GoodBase.Settings.get/1` on every render is cheap.

A setting resolves to the first source below that has a value:

1. **The environment.** When a setting names an `env` variable and `System.get_env/1` returns a non-empty value, `/admin/settings` displays it as read-only and it resolves to its `config` value or `default`. Your `config/runtime.exs` still reads that variable into the `config` path.
2. **A superadmin override.** Overrides live in `app_settings`, cache in ETS, and synchronize across nodes over `GoodBase.PubSub` with a 60-second reload fallback.
3. **Application config.** GoodBase reads from `config: [app, key | path]` and skips configured values that fail type casting.
4. **The setting default.** GoodBase falls back to the `:default` declared on the setting.

Keep secrets and boot-time values such as database URLs, ports, and hosts in environment variables rather than app settings.

### Changing settings from a terminal or script

An admin API key can read and change settings through the [admin CLI](../../clients/cli/README.md) or `/api/v1/admin/settings`:

```sh
goodbase settings --source auth
goodbase settings set debug_log:retention_days 14
goodbase settings reset debug_log:retention_days
```

`PATCH /api/v1/admin/settings` takes `setting_values`, an object of keys and values, and `reset`, a list of keys. It saves every change or none. Settings of type `:secret` or with `redact: true` come back as `[REDACTED]`, and the request log leaves out `setting_values`.

**Any admin API key with `api:write` can change settings, including login methods, and feature flags.** That includes keys created before these routes existed. Review the active keys at `/admin/api-keys` when you upgrade, and revoke those that should not have this access.

### Adding app settings in your app

Declare a group of settings in a `GoodBase.Settings.Source` module returning `%GoodBase.Settings.Setting{}` structs:

```elixir
defmodule MyApp.Settings.Billing do
  @behaviour GoodBase.Settings.Source

  alias GoodBase.Settings.Setting

  @impl true
  def key, do: "billing"

  @impl true
  def name, do: "Billing"

  @impl true
  def settings do
    [
      %Setting{
        key: "billing:trial_days",
        label: "Trial length (days)",
        description: "Days before a new account requires a payment method.",
        type: :integer,
        default: 14,
        config: [:my_app, MyApp.Billing, :trial_days],
        env: "BILLING_TRIAL_DAYS",
        min: 0,
        max: 90
      },
      %Setting{
        key: "billing:sync_enabled",
        label: "Background billing sync",
        description: "Keep subscription state synced with the payment provider.",
        type: :boolean,
        default: true,
        on_change: &MyApp.Billing.SyncSupervisor.sync/0
      },
      %Setting{
        key: "billing:support_email",
        label: "Billing contact email",
        description: "Shown on invoices and payment failure notices.",
        type: :string,
        default: "billing@example.com",
        max_length: 120
      }
    ]
  end
end
```

Each setting requires `:key`, `:label`, `:type`, and a `:default` that passes validation for its type. Supported types are `:boolean`, `:integer`, `:float`, `:string`, `:textarea`, `:secret`, and `:json`. Keys match `"<source key>:<name>"` in lowercase letters, digits, and underscores. Never rename a key, because overrides in `app_settings` reference it and orphaned rows are ignored. `:integer` and `:float` settings accept `:min` and `:max`. GoodBase trims `:string` values, rejects blank strings unless `allow_blank: true` is set, and accepts `:max_length` and `:options`. `:secret` settings, and any setting with `redact: true`, mask values in the UI and audit log.

List only your own source modules in `config/user_app.exs`:

```elixir
config :goodbase, GoodBase.Settings, sources: [MyApp.Settings.Billing]
```

Upstream's `Brand`, `Auth`, `DebugLog`, `RateLimit`, `Cache`, `Oauth`, and `Storage` sources are always present and must not be listed. When `:goodbase` starts, `GoodBase.Settings.Catalog.validate!/0` checks every source and raises `ArgumentError` on a listed upstream source, a duplicate or malformed key, an unknown type, or an invalid default. Registered sources get a panel at `/admin/settings` with validation, origin badges, and per-setting reset.

A source can implement `validate(values, scope)` to enforce cross-setting invariants across all of its keys, returning `:ok` or `{:error, message}`. GoodBase runs it on `GoodBase.Settings.put/3`, `GoodBase.Settings.put_many/2`, and `GoodBase.Settings.reset/2` before committing any row.

Read a setting anywhere by key. Unknown keys raise `ArgumentError`:

```elixir
GoodBase.Settings.get("billing:trial_days")
```

To customize upstream's brand defaults before any override, set `config :goodbase_web, :brand, name: "Acme", mark: "AC"` in `config/user_app.runtime.exs` (or `config/user_app.exs`, which recompiles `goodbase_web` on every edit). Superadmins can still override both at `/admin/settings`.

### Reacting to changes, writes, and tests

Set `:on_change` to a zero-arity function when changing a setting must take effect right away instead of on the next read. `GoodBase.Settings.Cache` runs it on every node where the resolved value changed, after local writes and after PubSub or periodic reloads, rescuing and logging any error. See `GoodBase.DebugLog.Supervisor.sync/0` for the pattern.

Programmatic writes must go through `GoodBase.Settings.put/3`, `GoodBase.Settings.put_many/2`, and `GoodBase.Settings.reset/2`, never directly to `app_settings`. All three validate values and source invariants, refuse environment-locked settings with `{:error, :locked}`, record `setting.updated` or `setting.reset` in the audit log, update the local ETS cache, and broadcast to the cluster.

Because `GoodBase.Settings.Cache` is one ETS table per node, tests that write overrides should run with `async: false` and clear modified keys in `on_exit` with `GoodBase.Settings.Cache.delete/1`, alongside restoring any `Application.put_env/3` or `System.put_env/2` changes. See `apps/goodbase/test/goodbase/settings_test.exs`.


## Saved views

A list page can let members choose its columns, column order, and sort order, filter it with LiveFilter, and save that setup as a named view. A view is either personal, labeled "Just me", or shared with the account, labeled "Everyone". Any member who can open the page manages their own personal views. Managing shared views requires the `views:manage` permission, which Admin holds by default. The account Users page, `GoodBaseWeb.AccountUsersLive`, is the reference implementation.

The full list state lives in the URL, so any list, saved or modified, can be shared as a link. When a saved view no longer fits the page, such as one filtered by a role that was deleted, the page opens without that part and tells the viewer what it dropped.

### Adding views to a list in your app

Describe the page with a `GoodBase.Views.Page` module. Its filters are the URL parameters LiveFilter writes, each paired with a `GoodBase.Views.Param` type. That same allowlist decides what both the URL and a saved view may hold:

```elixir
defmodule MyApp.Views.Pages.Orders do
  use GoodBase.Views.Page

  @impl true
  def key, do: "orders"

  @impl true
  def permission, do: "orders:view"

  @impl true
  def filters do
    [
      {"status", {:pattern, ~r/\Aeq\.(open|paid|refunded)\z/}},
      {"customer", :uuid}
    ]
  end

  @impl true
  def columns, do: ~w(number customer total status placed)

  @impl true
  def default_columns, do: ~w(number customer total status)

  @impl true
  def required_columns, do: ["number"]

  @impl true
  def sorts, do: ~w(placed.desc placed.asc total.desc total.asc)

  @impl true
  def built_in_views do
    [
      %{key: "all", label: "All", filters: %{},
        columns: default_columns(), sort: "placed.desc"},
      %{key: "open", label: "Open", filters: %{"status" => "eq.open"},
        columns: default_columns(), sort: "placed.desc"}
    ]
  end
end
```

Because the `customer` filter names a record, also implement `validate_refs/2`, which refuses to save a customer from another account, and `resolve/2`, which drops a deleted customer when the view opens. `GoodBase.Views.Pages.Members` implements both callbacks for roles.

Register the page module in `config/user_app.exs`. The upstream Members page is always present and must not be listed:

```elixir
config :goodbase, GoodBase.Views, pages: [MyApp.Views.Pages.Orders]
```

When `:goodbase` starts, `GoodBase.Views.Catalog.validate!/0` checks every page type. It raises `ArgumentError` on a duplicate or malformed key, a permission outside the catalog, default or required columns outside `columns/0`, or an empty `sorts/0`. Keys are stored on saved views, so never rename one.

In the LiveView, attach `GoodBaseWeb.ViewsHook` in `mount/3`. The hook handles saving, renaming, reordering, and deleting views, the column picker, filter bar updates, and live updates to shared views, so the page keeps only its own query and cells:

```elixir
def mount(_params, _session, socket) do
  {:ok,
   ViewsHook.attach(socket, MyApp.Views.Pages.Orders,
     path: &~p"/dashboard/accounts/#{&1.assigns.current_account.slug}/orders",
     columns: %{"number" => "Number", "customer" => "Customer",
                "total" => "Total", "status" => "Status", "placed" => "Placed"},
     filters: %{"status" => "Status", "customer" => "Customer"}
   )}
end

def handle_params(_params, _url, socket) do
  socket = ViewsHook.load(socket)
  state = socket.assigns.saved_views.state
  # LiveFilter.from_params(state.filters, config), then your context
  # function with state.sort and the translated filters...
  {:noreply, socket}
end
```

Render the controls and the columns from `@saved_views`:

```heex
<ViewsHook.bar id="orders" views={@saved_views} />
<LiveFilter.bar filter={@livefilter} theme={:neutral} variant={:neutral} />
<.table id="orders-table" rows={@streams.orders}>
  <:col
    :for={column <- @saved_views.state.columns}
    :let={{_id, order}}
    label={ViewsHook.column_label(@saved_views, column)}
    sort={ViewsHook.sort(@saved_views, column)}
  >
    <.order_cell column={column} order={order} />
  </:col>
</.table>
<ViewsHook.dialogs views={@saved_views} />
```

Every change patches the URL, so any list can be shared as a link. The modules the hook relies on, `GoodBaseWeb.ViewState` and `GoodBaseWeb.Components.Views`, are also public for pages that need a different layout, such as placing views in a sidebar.

## Email

`GoodBase.Mailer` sends login links and account notices. `config/runtime.exs` configures it from environment variables, so a deployment picks its provider without code changes. In development it defaults to the mailbox preview at `/dev/mailbox`. Tests always use `Swoosh.Adapters.Test` and ignore these variables.

* `MAILER_ADAPTER` selects the adapter: `disabled`, `smtp`, `mailgun`, `postmark`, `sendgrid`, `resend`, `brevo`, or `local` in development only. Setting `disabled` uses `Swoosh.Adapters.Logger` with `log_full_email: false`. `MAILER_ADAPTER` is required in production, including for `MIX_ENV=prod mix run` tasks.
* `MAIL_FROM` and `MAIL_FROM_NAME` set the default sender. `GoodBase.Mailer.default_from/0` returns `{name, address}` for your own emails.
* For `smtp`, `SMTP_HOST` is required, and `SMTP_PORT`, `SMTP_USERNAME`, and `SMTP_PASSWORD` are optional. STARTTLS on port 587 is the default and verifies the server certificate. Set `SMTP_SSL=true` for implicit TLS on port 465, or `SMTP_TLS=false` to disable TLS for a local relay such as Mailpit.
* For API providers, `MAILER_API_KEY` is required, `MAILER_DOMAIN` is required for `mailgun`, and `MAILER_BASE_URL` overrides the API endpoint, such as `https://api.eu.mailgun.net/v3` for Mailgun's EU region.

A missing required variable or an unknown adapter stops the app at boot and names the variable.

### Templates (email, SMS, components, and custom kinds)

GoodBase ships a multi-kind [Liquid](https://shopify.github.io/liquid/) template system in `GoodBase.Templates`, rendered with [Solid](https://hexdocs.pm/solid), for emails, SMS messages, reusable view components, and custom kinds your app registers. Superadmins override any template part at `/admin/templates`, while legacy `/admin/email-templates` links redirect to `/admin/templates?kind=email`. The admin editor includes kind-specific live previews, editable sample JSON for testing edge cases, and optional test actions such as "Send test to me" for email or a configured test sender for SMS.

Built-in kinds:

* **`"email"`.** An email template has `subject`, `text_body`, and an optional `html_body`. Each HTML body is a fragment wrapped in one shared layout editable at `/admin/templates/layout`, using `{{ content }}` and `{{ subject }}`, with the default in `apps/goodbase/priv/email_templates/layout.html.liquid`. Notification emails append their settings and unsubscribe footer after rendering so an override cannot remove it.
* **`"sms"`.** An SMS template has a single plain-text `body` part with non-blank validation and a live GSM-7 and UCS-2 encoding and segment counter in the admin preview. Configure an optional test sender with `config :goodbase, GoodBase.Templates.Kinds.SMS, test_sender: {MyApp.SMS, :send_template_test}`.
* **`"component"`.** A component template renders a reusable block inside Phoenix views and LiveViews with `<.template_block>`. Set `meta: %{format: :text | :markdown | :html}`. The `:text` format renders HEEx-escaped text. The `:markdown` format renders GitHub-flavored Markdown with [MDEx](https://mdelixir.dev/) and raw HTML disabled. `GoodBase.Templates.HTMLSanitizer`, built on [HtmlSanitizeEx](https://github.com/rrrene/html_sanitize_ex), scrubs both `:markdown` and `:html` output. Set `meta: %{format: :html, supports_slot: true}` and include `"content"` in `sample` to pass a LiveView inner block slot while keeping surrounding template markup sanitized.

A part without an override uses its built-in default in code. `GoodBase.Cache` caches parsed `%Solid.Template{}` ASTs and overrides using the TTL from `cache:email_templates_ttl_seconds`, and invalidates them across nodes on save or reset. When an overridden part fails to render, GoodBase falls back to its default, shows a warning banner on the template's admin page, and emits `[:goodbase, :templates, :render, :exception]` to the debug log.

Saving renders each changed part against the template's canonical `sample` variables in strict mode, so a typo such as `{{ user.emial }}` fails with its line number. Templates that take no variables can omit `sample`, which defaults to `%{}`. GoodBase disables the `render` and `include` tags.

### Adding templates in your app

Declare templates of any kind in a `GoodBase.Templates.Source` module. Existing `GoodBase.EmailTemplates.Source` modules also continue to work as `kind: "email"`:

```elixir
defmodule MyApp.Templates do
  @behaviour GoodBase.Templates.Source

  alias GoodBase.Templates.Template

  @dir Path.expand("../../priv/templates", __DIR__)
  for ext <- ~w(subject text html), do: @external_resource(Path.join(@dir, "invoice.#{ext}.liquid"))
  @invoice Template.read_defaults(@dir, "invoice",
             subject: "subject",
             text_body: "text",
             html_body: {"html", :optional}
           )

  @impl true
  def key, do: "billing"

  @impl true
  def name, do: "Billing"

  @impl true
  def templates do
    [
      %Template{
        key: "billing:invoice",
        kind: "email",
        label: "Invoice",
        description: "The monthly invoice of an account.",
        defaults: @invoice,
        sample: %{"account" => %{"name" => "Acme Corp"}, "total" => "$42.00"}
      },
      %Template{
        key: "billing:payment_failed_sms",
        kind: "sms",
        label: "Payment failed SMS",
        description: "Short alert sent when an invoice charge fails.",
        defaults: %{body: "Payment failed for {{ account.name }}. Update your card at {{ url }}"},
        sample: %{"account" => %{"name" => "Acme Corp"}, "url" => "https://example.com/billing"}
      },
      %Template{
        key: "billing:upgrade_banner",
        kind: "component",
        label: "Upgrade banner",
        description: "Markdown banner shown on the billing page.",
        defaults: %{body: "## Upgrade {{ account.name }}\n\nUnlock **unlimited seats**."},
        sample: %{"account" => %{"name" => "Acme Corp"}},
        meta: %{format: :markdown}
      }
    ]
  end
end
```

Register the source, along with any custom `GoodBase.Templates.Kind` modules, in `config/user_app.exs`:

```elixir
config :goodbase, GoodBase.Templates,
  kinds: [MyApp.Templates.Kinds.Slack],
  sources: [MyApp.Templates]
```

Then render or send each kind with string-keyed variables:

```elixir
# Email
GoodBase.EmailTemplates.deliver("billing:invoice", user.email, %{
  "account" => %{"name" => account.name},
  "total" => total
})

# SMS (or any other kind)
sms_body =
  GoodBase.Templates.render_part("billing:payment_failed_sms", :body, %{
    "account" => %{"name" => account.name},
    "url" => billing_url
  })
```

```heex
<%!-- View component (HTML, Markdown, or text) --%>
<.template_block
  key="billing:upgrade_banner"
  variables={%{"account" => %{"name" => @account.name}}}
/>
```

`GoodBase.EmailTemplates.render/2` returns email parts without sending, for emails that need custom headers or footers. Every template's `sample` must include every key callers pass, including `nil` values, because saving an override checks against it and boot validation rejects defaults that fail to render against their sample.

## Audit log

`GoodBase.Audit` records who did what to which resource in [GoodAudit](https://goodaudit.dev) through the `goodaudit_ex` client. Cloud delivery stays off until both `GOODAUDIT_API_KEY`, an `sk_` key, and `GOODAUDIT_URL` are set. Until then, `Audit.log/4` sends no entries to GoodAudit and returns `:ok`, though it still emits `[:goodbase, :audit, :logged]` telemetry unless `emit_telemetry_when_disabled: false` is configured.

Upstream records these audit actions:

* Sign-ins record `user.logged_in`.
* Member changes record `member.invited`, `member.roles_changed`, and `member.removed`.
* Role changes record `role.created`, `role.updated`, and `role.deleted`.
* Service account changes record `service_account.created`, `service_account.updated`, `service_account.permissions`, `service_account.suspended`, `service_account.resumed`, and `service_account.revoked`.
* Service account keys and OAuth clients record `service_account_credential.created` and `service_account_credential.revoked`.
* Admin API keys record `admin_api_key.created` and `admin_api_key.revoked`.
* Impersonation records `impersonation.started` and `impersonation.ended` on the impersonated user, including the impersonation `kind` and, when it ends, the `reason`.

Record your own actions the same way, inside the transaction of the change:

```elixir
Repo.transaction(fn ->
  invoice = Repo.update!(Invoice.void_changeset(invoice))

  :ok =
    GoodBase.Audit.log(scope, "invoice.voided", {"invoice", invoice.id},
      metadata: %{"number" => invoice.number}
    )

  invoice
end)
```

The scope's user is the actor and its account is the GoodAudit tenant, sent as `external_tenant_id`. While the scope impersonates another user, the actor is the person impersonating, and the entry's metadata includes an `impersonation` map with the impersonation `id`, `kind`, and `target_user_id`. The client IP and user agent come from the current request or LiveView. `log/4` enqueues a PgFlow job on queue `audit_deliver` that sends the entry and retries for about eight hours, so a GoodAudit outage never fails the change and a rolled-back transaction sends nothing. For reads and other GoodAudit API calls, use `GoodauditEx` with `GoodBase.Audit.client/0`.

## File storage

`GoodBase.Storage` manages cloud and local file storage built on `waffle`, `waffle_ecto`, and `ExAws.S3` over `Req`, tracking uploads in the `stored_files` table. Development defaults to local disk under `priv/uploads`, and tests default to an isolated in-memory store with `use_memory_backend: true`.

### Providers and configuration

Supported providers are `local`, `s3` for AWS S3, `r2` for Cloudflare R2, `tigris` for Tigris, and `custom` for any S3-compatible endpoint such as MinIO, Backblaze B2, or DigitalOcean Spaces. Every uploaded row records its `storage_provider` and `bucket`, so changing destination settings later does not break reads for existing files.

Secrets stay in environment variables read by `config/runtime.exs` and are never stored in the database:

* `STORAGE_ACCESS_KEY_ID` sets the access key ID, with `AWS_ACCESS_KEY_ID` as a fallback.
* `STORAGE_SECRET_ACCESS_KEY` sets the secret access key, with `AWS_SECRET_ACCESS_KEY` as a fallback.
* `STORAGE_R2_ACCOUNT_ID` derives `<account_id>.r2.cloudflarestorage.com` for `r2`.
* `AWS_SESSION_TOKEN` passes optional temporary credentials.
* `STORAGE_LOCAL_ROOT` overrides the filesystem root for the `local` backend.

Operational and destination settings live in `/admin/settings` under `GoodBase.Settings.Sources.Storage`: `storage:enabled`, `storage:provider`, `storage:direct_uploads`, `storage:bucket`, `storage:region`, `storage:endpoint`, `storage:public_url`, `storage:key_prefix`, `storage:path_style`, size limits, URL TTLs, and cleanup retention. Each setting that declares a `STORAGE_*` variable locks in `/admin/settings` when that variable is set in the environment. In `config/runtime.exs`, `BUCKET_NAME`, `AWS_REGION`, and `AWS_ENDPOINT_URL_S3` also act as config fallbacks when their corresponding `STORAGE_*` variables are unset. In production, setting `STORAGE_PROVIDER` to a cloud provider without its required credentials or bucket stops boot. Use **Test connection** at `/admin/settings?section=storage` to run a live `HeadBucket` or writable-directory check.

For direct browser-to-cloud `PUT` uploads on `s3`, `r2`, `tigris`, or `custom` S3-compatible providers, configure the bucket's CORS policy to allow `PUT` from your app origin with `Content-Type` in `AllowedHeaders`. Turning `storage:direct_uploads` off in `/admin/settings` routes uploads through the server without a deploy.

### Defining uploaders in your app

Upstream always registers the `general` uploader, `GoodBase.Storage.Uploaders.General`. Add typed uploaders in your user app with `use GoodBase.Storage.Uploader` and list them in `config/user_app.exs`:

```elixir
defmodule MyApp.Storage.Documents do
  use GoodBase.Storage.Uploader

  @impl true
  def key, do: "documents"

  @impl true
  def accept, do: ~w(.pdf .png .jpg .jpeg .webp .csv)

  @impl true
  def max_file_size, do: 25_000_000
end

# config/user_app.exs
config :goodbase, GoodBase.Storage, uploaders: [MyApp.Storage.Documents]
```

`GoodBase.Storage.Catalog.validate!/0` runs at startup and rejects duplicate or malformed keys, re-listed upstream uploaders, or permissions outside `GoodBase.Authorization.Catalog`.

An uploader with a `permission/0` or `read_permission/0` applies it to service accounts just as it does to members. When either callback returns `nil`, GoodBase refuses service accounts because nothing else would limit them. To allow service account API keys, return `true` from the matching optional callback:

```elixir
@impl true
def service_account_upload?, do: true

@impl true
def service_account_read?, do: true
```

A file uploaded with a service account key records the service account in `uploaded_by_service_account_id`.

### LiveView uploads

Wire a LiveView to `<.upload>`, defined in `GoodBaseWeb.Components.Forms.upload/1`, using `GoodBaseWeb.Storage.Upload`:

* `allow_storage_upload(socket, :attachment, "documents")` enforces the uploader's accepted types and size limit, attaches `Waffle.LiveView` validation, and enables direct presigned `PUT` through the `GoodBaseS3` JS uploader defined in `assets/js/uploaders.js` and registered in `app.js` on cloud providers for `:original`-only uploaders. Uploaders with synchronous Waffle transforms, `local` storage, or `storage:direct_uploads` set to `false` fall back to server-side uploads.
* `consume_storage_uploads(socket, :attachment, scope)` confirms direct uploads with `HeadObject` or stores server uploads, returning `{:ok, [%StoredFile{}], socket}` or `{:error, reason, socket}`.
* `cancel_storage_upload(socket, :attachment, ref, scope)` cancels an entry and cleans up any pending row.
* `present_file(scope, stored_file)` builds the plain map accepted by `<.upload files={...} preview />`.

### Permissions, admin console, and cleanup

The `Files` permission feature defines `files:view`, `files:upload`, and `files:delete` for Admin and Member by default, plus `files:manage` for Admin to delete another member's upload. GoodBase serves private files through short-lived signed URLs: a presigned S3 `GET` on cloud providers, or a signed `Phoenix.Token` route at `GET /storage/files/:token` on `local` and `memory` backends. Active content types such as SVG or HTML always force `Content-Disposition: attachment`.

Superadmins can inspect, filter, download, upload, and delete files across the installation at `/admin/files`. Deletes soft-delete inside the transaction so rollbacks never destroy live objects. `GoodBase.Storage.CleanupPendingJob` runs hourly to remove expired pending uploads, and `GoodBase.Storage.PurgeDeletedJob` runs daily to purge soft-deleted objects asynchronously.

### JSON API, CLI, and MCP tools

`/api/v1/files` exposes seven account-scoped endpoints: `GET /api/v1/files`, `POST /api/v1/files` accepting JSON base64 or multipart form-data, `POST /api/v1/files/presign`, `POST /api/v1/files/:id/confirm`, `GET /api/v1/files/:id`, `GET /api/v1/files/:id/url`, and `DELETE /api/v1/files/:id`. The Rust CLI wraps them under `goodbase files` with subcommands `list`, `get`, `url`, `create`, `presign`, `confirm`, and `delete`.

For MCP, add `GoodBase.Storage.MCP.FileTools` to your server's `components:`, or set `config :goodbase, GoodBase.MCP, server: GoodBase.Storage.MCP.Server` to expose the eight file tools alongside `whoami`: `list_file_uploaders`, `list_files`, `get_file`, `get_file_url`, `upload_file`, `presign_file_upload`, `confirm_file_upload`, and `delete_file`. Both the JSON API and MCP omit internal `storage_key` and `bucket` fields from responses.

