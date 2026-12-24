# Platform services

## Encryption at rest (vault)

`GoodBase.Vault` encrypts secrets that core, the optional apps, plugins and
your app store in the database, such as webhook signing secrets. Every value
belongs to a namespace, such as `"webhooks.signing_secrets"`, and each
namespace has its own keyring: one active key that encrypts, plus any
decrypt-only keys kept during a rotation. Values use AES-256-GCM, and each
stored value names the key that wrote it. The vault never stores or reads
plain text in place of a ciphertext.

Namespaces are declared in code. Webhooks declares
`"webhooks.signing_secrets"` and requires it when webhooks is on. Analytics
declares `"analytics.connector_credentials"` for GoodAnalytics connector
credentials; saving one without a key raises and stores nothing. To declare
your own, see "Encryption at rest" in [platform.md](../extensibility/platform.md#encryption-at-rest).

### Environment variables

Each variable holds a base64-encoded 32-byte key. Generate one with
`openssl rand -base64 32`. The vault reads them when the app starts.

* `GOODBASE_VAULT_KEY`: the root key. Each namespace gets its own key derived
  from it with HKDF-SHA256, so one variable covers every namespace.
* `GOODBASE_VAULT_KEY_PREVIOUS`: the previous root key, set only during a
  rotation. Its derived keys decrypt but never encrypt. It is ignored while
  `GOODBASE_VAULT_KEY` is unset.
* `GOODBASE_VAULT_KEY_<NS>` and `GOODBASE_VAULT_KEY_<NS>_PREVIOUS`: a key for
  one namespace. `<NS>` is the namespace ID in upper case with `.` written as
  `__` and `-` as `_`, so `webhooks.signing_secrets` reads
  `GOODBASE_VAULT_KEY_WEBHOOKS__SIGNING_SECRETS`.

A namespace takes its active key from the first of these that has one:
dev and test config (`config :goodbase, GoodBase.Vault, namespaces:`, or an
optional app's entry under `config :goodbase, :extra_vault_ciphers`), the
namespace's own `GOODBASE_VAULT_KEY_<NS>`, the key derived from
`GOODBASE_VAULT_KEY`, then a custom key source the namespace declares. Keys
from the later ones still decrypt. Setting `GOODBASE_VAULT_KEY_<NS>` on a
namespace that already has data under the derived key therefore makes the new
key active and keeps the derived key for reads, until you re-encrypt.

`dev.exs` and `test.exs` set fixed keys for the upstream namespaces, so you set
no variables locally. Your own namespaces need keys in
`config/user_app.dev.exs` and `config/user_app.test.exs`, and those files list
only your namespaces; the upstream keys stay in place.

### Derived or dedicated keys

Namespaces use a key derived from `GOODBASE_VAULT_KEY` by default. A namespace
declared with `key: :dedicated` ignores the derived key and needs its own
`GOODBASE_VAULT_KEY_<NS>` (or a custom key source). Choose `:dedicated` when
the namespace must be rotated or revoked on its own schedule, or when the
people or systems that hold `GOODBASE_VAULT_KEY` must not be able to read it.
Rotating `GOODBASE_VAULT_KEY` rotates every derived namespace at once.

### Boot

The vault resolves every keyring when the app starts and refuses to start,
listing every problem at once, when:

* a required namespace has no active key;
* a key variable is set but is not a base64-encoded 32-byte value;
* a valid key is not the key that wrote the namespace's data.

Errors and logs name namespaces and variables, never key values or plain text.
A namespace that is not required may have no key. Reading or writing its
values then raises `GoodBase.Vault.NoKeyError`.

### Wrong-key check

The `vault_key_checks` table holds, per namespace, a known value encrypted
with each key that has been active. At boot, every configured key must
decrypt its own row, and a namespace with rows must have a row for at least
one configured key. So a typo in `GOODBASE_VAULT_KEY`, or a freshly generated
key on a database that already holds data, stops boot instead of writing new
values under a key nothing else can read. The check is skipped when the table
does not exist yet, before `mix ecto.migrate`.

When the old key is truly gone and you accept that its data is unreadable, for
example after restoring a database whose key was lost, record the current key
as the namespace's key:

    mix goodbase.vault.accept_key webhooks.signing_secrets

Values written by the old key stay unreadable. Never generate a new key to make
boot pass. Restore the old key instead.

### Rotating a key

1. Move the current key to the `_PREVIOUS` variable: `GOODBASE_VAULT_KEY` to
   `GOODBASE_VAULT_KEY_PREVIOUS`, or `GOODBASE_VAULT_KEY_<NS>` to
   `GOODBASE_VAULT_KEY_<NS>_PREVIOUS`.
2. Set the new key (`openssl rand -base64 32`) on every node.
3. Deploy. New values use the new key; old values still decrypt.
4. Re-encrypt the stored values onto the new key. Run it until it rewrites
   nothing:

        bin/goodbase eval "GoodBase.Release.vault_reencrypt()"
        bin/goodbase eval 'GoodBase.Release.vault_reencrypt("webhooks.signing_secrets")'

   With Mix, run `mix goodbase.vault.reencrypt` (add
   `--namespace webhooks.signing_secrets` for one namespace).
5. Check the counts per key ID:

        bin/goodbase eval "GoodBase.Release.vault_status()"

   or `mix goodbase.vault.status`. Each namespace must show only its active
   key and no `:unknown` values.
6. Unset the `_PREVIOUS` variable and deploy again.

If you set a new key without moving the old one to `_PREVIOUS`, the wrong-key
check stops boot. Re-encryption and status cover the namespaces that declare
what to re-encrypt. Re-encryption walks rows in batches of 500 and only
overwrites a value that has not changed since it was read, so it is safe while
the app runs. It leaves values whose key is not in the keyring alone and logs
how many there were.

### Trust model

Namespaces give each owner its own key and keep one owner's values from
decrypting as another's. They are not a security boundary inside the BEAM:
any code running in the release, including every plugin, can call
`GoodBase.Vault.decrypt/2` on any namespace. Admit only plugins you trust
with every secret the app stores.


## Cache

`GoodBase.Cache` is a shared [Nebulex](https://github.com/elixir-nebulex/nebulex)
cache configured with `Nebulex.Adapters.Coherent`: reads stay in local ETS and
writes or deletes broadcast invalidation events to other nodes over
`GoodBase.PubSub`.

For cache-aside reads, use `GoodBase.Cache.read_through/3` so populating a
local cache on a miss does not evict peers, and call `GoodBase.Cache.delete!/1`
when the underlying record changes:

```elixir
GoodBase.Cache.read_through({:plan, account_id}, fn -> load_plan(account_id) end,
  ttl: :timer.minutes(5)
)
```

To use a different adapter (such as `Nebulex.Adapters.Local` or Redis), set
`config :goodbase, GoodBase.Cache, adapter: ...` in `config/user_app.exs`.
Superadmins can turn read-through caching on or off (`cache:enabled`, or locked
by `CACHE_ENABLED` in the environment) and adjust per-feature TTLs
(`cache:feature_flags_ttl_seconds`, `cache:feature_flags_stale_ttl_seconds`,
`cache:feature_flags_fail_closed_on_error`, `cache:email_templates_ttl_seconds`,
and `cache:oauth_metadata_ttl_seconds`) at `/admin/settings`; turning the cache
off flushes every node's local cache. Tests run with `bypass_mode: true` so
`async: true` tests stay isolated; tests that exercise caching start a dynamic
cache with `bypass_mode: false` and run inside
`GoodBase.Cache.with_dynamic_cache/2`.

## Feature flags

A feature flag is a named switch stored in the database and managed by
superadmins at `/admin/feature-flags` (or through the admin MCP server). Code
checks a flag by name, passing the current scope (or an account/user):

```elixir
if GoodBase.FeatureFlags.enabled?(:new_checkout, socket.assigns.current_scope) do
  # ...
end

# Or inspect why a flag evaluated the way it did:
%{enabled?: enabled?, reason: reason} = GoodBase.FeatureFlags.evaluate(:new_checkout, socket.assigns.current_scope)
```

Flags evaluate in strict precedence order:

1. **User override** (`allow` or `deny` in `feature_flag_users`)
2. **Account override** (`allow` or `deny` in `feature_flag_accounts`)
3. **Group overrides** (`feature_flag_groups`; if multiple groups match, any `deny` beats `allow`)
4. **Global switch** (`enabled: true` on `feature_flags`)
5. **Percentage rollout** (`:accounts` and `:users` with deterministic SHA-256 bucketing, or `:time` with per-check random sampling, configured in basis points `1..9_999`, or `:none` to clear)
6. **Default** (`false`)

Without a target (`enabled?(:new_checkout)`), only the global switch and `:time`
rollouts apply. A flag that does not exist evaluates to `false`, so you can ship
the check before creating the flag. Names are lowercase letters, digits and
underscores, starting with a letter, and cannot be renamed. All scoped
superadmin mutations are written to `GoodBase.Audit` and invalidated across
nodes over PubSub.

### Custom targeting groups

GoodBase ships built-in groups (`superadmins`, `account_owners`,
`active_accounts`, `suspended_accounts`). A user app can register
domain-specific groups by implementing `GoodBase.FeatureFlags.GroupSource`:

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

### Declaring flags in code (optional catalog)

User apps can optionally declare flags in code with descriptions, owners, and
sunset dates by implementing `GoodBase.FeatureFlags.Source`:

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

The catalog is advisory—a declared flag still evaluates to `false` until a
superadmin configures and enables it. When at least one source declares flags,
`/admin/feature-flags` shows a **Declared in code** panel with one-click
configure, flags past their `sunset_on` date with warning badges, and tags
DB-only flags as **Ad-hoc**.

### Cache resilience and operations

Feature flag reads are cached per flag in `GoodBase.Cache` using a soft TTL
(`cache:feature_flags_ttl_seconds`, default `300`, with ±10% jitter) plus a
stale fallback window (`cache:feature_flags_stale_ttl_seconds`, default `3600`).
If Postgres encounters a transient error after the soft TTL expires, GoodBase
continues serving the last known snapshot for 15 seconds between retries and
emits `[:goodbase, :feature_flags, :load, :error]`. Cold cache misses raise by
default so misconfigurations surface loudly in dev/test; operators who prefer
degraded-off behavior in production can enable
`cache:feature_flags_fail_closed_on_error` at `/admin/settings` or via config:

```elixir
config :goodbase, GoodBase.FeatureFlags,
  stale_ttl_seconds: 3600,
  fail_closed_on_error: true
```

Use `GoodBase.FeatureFlags.warm_cache/0` in release startup tasks to preload
all flags into the local node's cache without broadcasting invalidations, and
`GoodBase.FeatureFlags.flush_cache/0` to evict all feature flag cache entries
across the cluster.

In a test, create the flag you need with
`GoodBase.FeatureFlags.create_flag(%{name: "new_checkout", enabled: true})`.

## App settings

`GoodBase.Settings` holds installation-wide settings that superadmins change at
`/admin/settings` without a deploy. Upstream ships authentication
(`auth:magic_link_enabled`, `auth:password_enabled`,
`auth:registration_enabled`, `auth:require_email_confirmation`, plus any
registered pluggable login methods), the product brand (`brand:name`,
`brand:mark`), the debug log (`debug_log:enabled`, `debug_log:retention_days`),
rate limiting (`rate_limit:enabled`, plus each upstream bucket's limit and
window), and OAuth registration (`oauth:dcr_allow_any_https`). Each read hits a
per-node ETS cache (`GoodBase.Settings.Cache`) and never queries the database,
so calling `GoodBase.Settings.get/1` on every render is cheap.

A setting resolves to the first of:

1. The environment: when a setting names an `env` variable and
   `System.get_env/1` returns a non-empty value, `/admin/settings` shows it
   read-only and it resolves to its `config` value (or `default`). Your
   `config/runtime.exs` still reads that variable into the `config` path.
2. A superadmin's override, stored in `app_settings`, cached in ETS, and kept
   in sync across nodes over `GoodBase.PubSub` with a 60-second reload fallback.
3. Application config at `config: [app, key | path]`. Configured values that
   fail type casting are skipped.
4. The `default` declared on the setting.

Keep secrets and boot-time values (database URLs, ports, hosts) in environment
variables rather than app settings.

### Adding app settings in your app

Declare a group of settings in a `GoodBase.Settings.Source` module returning
`%GoodBase.Settings.Setting{}` structs:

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

Each setting requires `:key`, `:label`, `:type` (`:boolean`, `:integer`, or
`:string`), and a `:default` that passes validation for its type. Keys match
`"<source key>:<name>"` in lowercase letters, digits, and underscores, and are
never renamed because overrides in `app_settings` name them (orphaned rows are
ignored). Integers accept `:min` and `:max`; strings are trimmed, cannot be
blank, and accept `:max_length`.

List only your own source modules in `config/user_app.exs`:

```elixir
config :goodbase, GoodBase.Settings, sources: [MyApp.Settings.Billing]
```

Upstream's `Auth`, `Brand`, `DebugLog`, `Oauth`, and `RateLimit` sources are
always present and must not be listed. When `:goodbase` starts,
`GoodBase.Settings.Catalog.validate!/0` checks every source and raises
`ArgumentError` on a listed upstream source, a duplicate or malformed key, an
unknown type, or an invalid default. Registered sources automatically get a
panel at `/admin/settings` with validation, origin badges, and per-setting
reset.

A source can optionally implement `validate(values, scope)` to enforce
cross-setting invariants across all of its keys (returning `:ok` or
`{:error, message}`). It runs on `GoodBase.Settings.put/3`,
`GoodBase.Settings.put_many/2`, and `GoodBase.Settings.reset/2` before any row
is committed.

Read a setting anywhere by key (unknown keys raise `ArgumentError`):

```elixir
GoodBase.Settings.get("billing:trial_days")
```

To customize upstream's brand defaults before any override, set
`config :goodbase_web, :brand, name: "Acme", mark: "AC"` in
`config/user_app.exs`; superadmins can still override both at `/admin/settings`.

### Reacting to changes, writes and tests

Set `:on_change` to a zero-arity function when changing a setting must take
effect right away instead of on the next read. `GoodBase.Settings.Cache` runs
it on every node where the resolved value changed (after local writes and after
PubSub or periodic reloads), rescuing and logging any error. See
`GoodBase.DebugLog.Supervisor.sync/0` for the pattern.

Programmatic writes go through `GoodBase.Settings.put/3`,
`GoodBase.Settings.put_many/2`, and `GoodBase.Settings.reset/2`, never directly
to `app_settings`. All validate values and source invariants, refuse env-locked
settings with `{:error, :locked}`, record `setting.updated` or `setting.reset`
in the audit log, update the local ETS cache, and broadcast to the cluster.

Because `GoodBase.Settings.Cache` is one ETS table per node, tests that write
overrides should run with `async: false` and clear modified keys in `on_exit`
with `GoodBase.Settings.Cache.delete/1`, alongside restoring any
`Application.put_env/3` or `System.put_env/2` changes. See
`apps/goodbase/test/goodbase/settings_test.exs`.


## Saved views

A list page can let members choose its columns, their order and the sort,
filter it with LiveFilter, and save that setup as a named view. A view is
personal ("Just me") or shared with the account ("Everyone"). Any member who
can open the page manages their own views; shared views need `views:manage`,
which Admin holds by default. The account Users page
(`GoodBaseWeb.AccountUsersLive`) is the reference.

The whole state lives in the URL, so any list, saved or modified, can be
shared as a link. A saved view that no longer fits the page, such as one
filtered by a role that was deleted, opens without that part and says so.

### Adding views to a list in your app

Describe the page with a page type. Its filters are the URL parameters
LiveFilter writes, each with a `GoodBase.Views.Param` type; the same list
decides what the URL and a saved view may hold.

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

The `customer` filter names a record, so also write `validate_refs/2`, which
refuses to save a customer of another account, and `resolve/2`, which drops
one that no longer exists when the view opens
(`GoodBase.Views.Pages.Members` does both for roles).

List it in your config. The upstream Members page is always present and must
not be listed:

    config :goodbase, GoodBase.Views, pages: [MyApp.Views.Pages.Orders]

When `:goodbase` starts, every page type is checked, and a duplicate or
malformed key, a permission outside the catalog, default columns outside
`columns/0` or an empty `sorts/0` raises `ArgumentError`. Keys are stored on
views, so never rename one.

In the LiveView, attach `GoodBaseWeb.ViewsHook` in `mount`. It handles
saving, renaming, reordering and deleting views, the column picker, the
filter bar's updates and live changes to shared views, so the page keeps
only its own query and cells:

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

Render the controls and the columns from `@saved_views`:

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

Every change patches the URL, so any list can be shared as a link. The
building blocks the hook uses, `GoodBaseWeb.ViewState` and the components
in `GoodBaseWeb.Components.Views`, are public too, for a page that needs a
different layout, such as the views in a sidebar.

## Email

`GoodBase.Mailer` sends login links and account notices. `config/runtime.exs`
configures it from environment variables, so a deployment picks its provider
without code changes. In dev it defaults to the mailbox preview at
`/dev/mailbox`; tests always use `Swoosh.Adapters.Test` and ignore these
variables.

* `MAILER_ADAPTER`: `smtp`, `mailgun`, `postmark`, `sendgrid`, `resend`,
  `brevo`, or `local` (dev only). Required in production, including for
  `MIX_ENV=prod mix run` tasks such as the migration command above.
* `MAIL_FROM` and `MAIL_FROM_NAME`: the sender. `GoodBase.Mailer.default_from/0`
  returns it as `{name, address}` for your own emails.
* For `smtp`: `SMTP_HOST` (required), `SMTP_PORT`, `SMTP_USERNAME`,
  `SMTP_PASSWORD`. STARTTLS on port 587 is the default and verifies the
  server's certificate. `SMTP_SSL=true` uses implicit TLS on port 465;
  `SMTP_TLS=false` turns TLS off for a local relay such as Mailpit.
* For the API providers: `MAILER_API_KEY` (required), `MAILER_DOMAIN` (required
  for `mailgun`), and `MAILER_BASE_URL` to change the API endpoint, such as
  `https://api.eu.mailgun.net/v3` for Mailgun's EU region.

A missing required variable or an unknown adapter stops the app at boot with
the variable's name.

### Templates (Email, SMS, Components, and Custom Kinds)

GoodBase ships a multi-kind [Liquid](https://shopify.github.io/liquid/) template
system (`GoodBase.Templates`, rendered with [Solid](https://hexdocs.pm/solid))
for emails, SMS messages, reusable view components, and any custom kinds your
app registers. Superadmins override any template part at `/admin/templates`
(`/admin/email-templates` redirects to `/admin/templates?kind=email`), with
kind-specific live previews, editable preview sample JSON for testing edge
cases, and optional test actions ("Send test to me" for email, or a configured
test sender for SMS).

Built-in kinds:

- **`"email"`** — `subject`, `text_body`, and optional `html_body`. Every HTML
  body is a fragment wrapped in one shared layout editable at
  `/admin/templates/layout` (`{{ content }}` and `{{ subject }}`, default in
  `apps/goodbase/priv/email_templates/layout.html.liquid`). Notification emails
  append their settings and unsubscribe footer after rendering so an override
  cannot remove it.
- **`"sms"`** — single plain-text `body` part with non-blank validation and a
  live GSM-7 / UCS-2 encoding and segment counter in the admin preview. Configure
  an optional test sender via
  `config :goodbase, GoodBase.Templates.Kinds.SMS, test_sender: {MyApp.SMS, :send_template_test}`.
- **`"component"`** — reusable blocks rendered inside Phoenix views and
  LiveViews via `<.template_block>`. Set `meta: %{format: :text | :markdown | :html}`:
  `:text` renders HEEx-escaped text, `:markdown` renders GitHub-flavored Markdown
  via [MDEx](https://mdelixir.dev/) (raw HTML disabled), and both `:markdown` and
  `:html` outputs are scrubbed through `GoodBase.Templates.HTMLSanitizer`
  ([HtmlSanitizeEx](https://github.com/rrrene/html_sanitize_ex)). Set
  `meta: %{format: :html, supports_slot: true}` (with `"content"` in `sample`) to
  pass a LiveView inner block slot while keeping surrounding template markup
  sanitized.

A part without an override uses its built-in default in code. Parsed
`%Solid.Template{}` ASTs and overrides are cached in `GoodBase.Cache` (TTL from
`cache:email_templates_ttl_seconds`) and invalidated across nodes on save or reset. A
part that fails to render falls back to its default, surfaces a warning banner on
the template's admin page, and emits `[:goodbase, :templates, :render, :exception]`
to the debug log.

Saving renders each changed part against the template's canonical `sample`
variables in strict mode, so `{{ user.emial }}` is refused with its line number.
Templates that take no variables can omit `sample` (defaults to `%{}`). The
`render` and `include` tags are disabled.

### Adding templates in your app

Declare templates of any kind in a `GoodBase.Templates.Source` module (existing
`GoodBase.EmailTemplates.Source` modules also continue to work as `kind: "email"`):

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

Register the source (and any custom `GoodBase.Templates.Kind` modules) in
`config/user_app.exs`:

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

`GoodBase.EmailTemplates.render/2` returns email parts without sending (for
emails that need custom headers or footers). Every template's `sample` must hold
every key callers pass, including `nil` ones, because saving an override checks
against it and boot validation refuses defaults that fail to render against
their sample.

## Audit log

`GoodBase.Audit` records who did what to which resource in
[GoodAudit](https://goodaudit.dev), through the `goodaudit_ex` client. It is off
until `GOODAUDIT_API_KEY` (an `sk_` key) and `GOODAUDIT_URL` are set; until
then `Audit.log/4` does nothing.

Upstream records sign-ins (`user.logged_in`), member changes
(`member.invited`, `member.roles_changed`, `member.removed`), role changes
(`role.created`, `role.updated`, `role.deleted`), service accounts
(`service_account.created`, `.updated`, `.permissions`, `.suspended`, `.resumed`,
`.revoked`), their keys and OAuth clients
(`service_account_credential.created`, `.revoked`), admin
keys (`admin_api_key.created`, `.revoked`) and impersonation
(`impersonation.started`, `impersonation.ended`, on the impersonated user,
with the impersonation's `kind` and, when it ends, the `reason`). Record your own actions the same way,
inside the transaction of the change:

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

The scope's user is the actor and its account the GoodAudit tenant
(`external_tenant_id`). While the scope impersonates, the actor is the person
impersonating, and the entry's metadata gains an `impersonation` map with the
impersonation's `id`, `kind` and the `target_user_id` the change was made as. The client IP and user agent come from the current
request or LiveView. `log/4` enqueues a PgFlow job (`audit_deliver`) that sends
the entry and retries for about eight hours, so a GoodAudit outage never fails
the change, and a rolled-back change sends nothing. For reads and other
GoodAudit calls, use `GoodauditEx` with `GoodBase.Audit.client/0`.

## File storage

`GoodBase.Storage` provides managed cloud and local file storage built on
Waffle (`waffle` + `waffle_ecto`) and `ExAws.S3` over `Req`, tracked in the
`stored_files` table. Development defaults to local disk (`priv/uploads`) and
tests default to an isolated in-memory store (`use_memory_backend: true`).

### Providers and configuration

Supported providers are `local`, `s3` (AWS S3), `r2` (Cloudflare R2), `tigris`
(Tigris), and `custom` (any S3-compatible endpoint such as MinIO, Backblaze B2,
or DigitalOcean Spaces). Every uploaded row records its `storage_provider` and
`bucket`, so changing destination settings later does not break reads for
existing files.

Secrets stay in environment variables read by `config/runtime.exs` and are
never stored in the database:

* `STORAGE_ACCESS_KEY_ID` (fallback `AWS_ACCESS_KEY_ID`)
* `STORAGE_SECRET_ACCESS_KEY` (fallback `AWS_SECRET_ACCESS_KEY`)
* `STORAGE_R2_ACCOUNT_ID`: derives `<account_id>.r2.cloudflarestorage.com` for `r2`
* `AWS_SESSION_TOKEN`: optional temporary credentials
* `STORAGE_LOCAL_ROOT`: optional filesystem root for the `local` backend

Operational and destination settings (`storage:enabled`, `storage:provider`,
`storage:direct_uploads`, `storage:bucket`, `storage:region`,
`storage:endpoint`, `storage:public_url`, `storage:key_prefix`,
`storage:path_style`, size limits, URL TTLs, and cleanup retention) live in
`/admin/settings` (`GoodBase.Settings.Sources.Storage`). Each setting with a
matching `STORAGE_*` variable locks when set in the environment (`BUCKET_NAME`,
`AWS_REGION`, and `AWS_ENDPOINT_URL_S3` also act as fallbacks). In production,
setting `STORAGE_PROVIDER` to a cloud provider without its required credentials
or bucket fails fast at boot. Use **Test connection** in
`/admin/settings?section=storage` to run a live `HeadBucket` (or writable-dir)
check.

For direct browser-to-cloud `PUT` uploads on S3, R2, or Tigris, configure the
bucket's CORS policy to allow `PUT` from your app origin with `Content-Type` in
`AllowedHeaders`. Turning `storage:direct_uploads` off in `/admin/settings`
routes uploads through the server immediately without a deploy.

### Defining uploaders in your app

Upstream always registers the `general` uploader (`GoodBase.Storage.Uploaders.General`).
Add typed uploaders in your user app with `use GoodBase.Storage.Uploader` and
list them in `config/user_app.exs`:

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

`GoodBase.Storage.Catalog.validate!/0` runs at startup and rejects duplicate or
malformed keys, re-listing upstream uploaders, or naming permissions outside
`GoodBase.Authorization.Catalog`.

An uploader with a `permission/0` or `read_permission/0` applies it to service
accounts as it does to members. When one of them is `nil`, service accounts are
refused, because nothing else would limit them. To let their API keys in, return
`true` from the matching optional callback:

```elixir
@impl true
def service_account_upload?, do: true

@impl true
def service_account_read?, do: true
```

A file uploaded with a key records the service account in
`uploaded_by_service_account_id`.

### LiveView uploads

Wire a LiveView to `<.upload>` (`GoodBaseWeb.Components.Forms.upload/1`) using
`GoodBaseWeb.Storage.Upload`:

* `allow_storage_upload(socket, :attachment, "documents")` enforces the
  uploader's accepted types and size limit, wires `Waffle.LiveView` validation,
  and automatically enables direct presigned `PUT` (via the `GoodBaseS3` JS
  uploader in `app.js`) on cloud providers for `:original`-only uploaders.
  Uploaders with synchronous Waffle transforms, `local` storage, or
  `storage:direct_uploads` set to `false` fall back to server-side uploads.
* `consume_storage_uploads(socket, :attachment, scope)` confirms direct uploads
  (via `HeadObject`) or stores server uploads, returning `{:ok, [%StoredFile{}]}`.
* `cancel_storage_upload(socket, :attachment, ref, scope)` cancels an entry and
  cleans up any pending row.
* `present_file(scope, stored_file)` builds the plain map accepted by
  `<.upload files={...} preview />`.

### Permissions, admin console, and cleanup

The `Files` permission feature defines `files:view`, `files:upload`, and
`files:delete` (Admin and Member by default) plus `files:manage` (Admin, needed
to delete another member's upload). Private files are always served via
short-lived signed URLs: presigned S3 `GET` on cloud providers, or a signed
`Phoenix.Token` route at `GET /storage/files/:token` on `local`/`memory`. Active
content types (such as SVG or HTML) always force `Content-Disposition: attachment`.

Superadmins can inspect, filter, download, upload, and delete files across the
installation at `/admin/files`. Deletes soft-delete inside the transaction so
rollbacks never destroy live objects; `GoodBase.Storage.CleanupPendingJob`
(hourly) and `GoodBase.Storage.PurgeDeletedJob` (daily) sweep expired pending
uploads and soft-deleted objects asynchronously.

### JSON API, CLI, and MCP tools

`/api/v1/files` exposes seven account-scoped endpoints (`GET /api/v1/files`,
`POST /api/v1/files` accepting JSON base64 or multipart form-data,
`POST /api/v1/files/presign`, `POST /api/v1/files/:id/confirm`,
`GET /api/v1/files/:id`, `GET /api/v1/files/:id/url`, and
`DELETE /api/v1/files/:id`). The Rust CLI wraps them under `goodbase files`
(`list`, `get`, `url`, `create`, `presign`, `confirm`, `delete`).

For MCP, add `GoodBase.Storage.MCP.FileTools` to your server's `components:`, or
point `config :goodbase, GoodBase.MCP, server:` at
`GoodBase.Storage.MCP.Server` to expose the eight file tools (`list_file_uploaders`,
`list_files`, `get_file`, `get_file_url`, `upload_file`, `presign_file_upload`,
`confirm_file_upload`, `delete_file`) alongside `whoami`. Both the JSON API and
MCP omit internal `storage_key` and `bucket` fields from responses.

