# Platform extensions

Put application config in `config/user_app.exs` and runtime secrets in the
environment. Optional apps register keyed entries under the matching `:extra_*`
setting, and setting a key to `false` removes that contribution. Restart after
changing catalog or MCP configuration.

## Installation catalogs

Keep these lists, or move an entry to the matching host contribution using the
[ID map and provider setup](registries.md#installation-catalogs). The table
below omits the `GoodBase.` prefix and writes `Module[:option]` for options
under `:goodbase`.

| Existing config and named extras | Retained reader | Hook key and conflicts |
| --- | --- | --- |
| `Notifications[:sources]`, `:extra_notification_sources` | `Notifications.Catalog.sources/0` | `notifications.sources` rejects repeated built-ins and duplicate notification kind names. |
| `Notifications[:channels]`, `:extra_notification_channels` | `Notifications.Catalog.adapters/0`, `channels/0` | `notifications.channels` rejects duplicate channel keys, including built-ins. |
| `Templates[:kinds]`, `:extra_template_kinds` | `Templates.Catalog.kinds/0` | `templates.kinds` rejects repeated built-ins and duplicate kind keys. |
| `Templates[:sources]`, `:extra_template_sources`, `EmailTemplates[:sources]`, `:extra_email_template_sources` | `Templates.Catalog.sources/0` | Both source families use `templates.sources`. Repeated legacy modules collapse, while a native overlap or duplicate template key fails validation. |
| `Templates[:custom_filters]`, `:extra_template_filters` | `Templates.Liquid.validate_filters!/0` | `templates.filters` accepts trusted modules. Duplicate exported function names with the same arity fail validation. |

Remove the original entry from every applicable list in the deployment that
adds its replacement. Boot rejects duplicate contributions and overlapping
modules or keys. Bridge handlers declare the original module and callback in
`Handler.legacy`. For the first four rows, those callbacks are `kinds`, `key`,
`key`, and `templates`. The catalog selects the registered implementations,
while delivery, rendering, Liquid filters, OAuth provisioning, and MCP dispatch
keep their own APIs and validation.

## Rolling back schema changes

Back up account metadata, user metadata, and channel settings before rolling
back migrations, and pause writes and delivery workers. Older schemas require a
tenant for every notification, at least one built-in delivery, built-in
preferences only, globally unique template keys, and saved view page names
matching `^[a-z][a-z_]{0,62}$`. Export and reconcile incompatible rows first.
PostgreSQL rejects the rollback if a restored constraint would invalidate
existing data. Dropping the added columns also removes any metadata and channel
delivery history they contain.

## OAuth and API key scopes

```elixir
config :goodbase, GoodBase.Oauth,
  scopes: [%{name: "reports:view", label: "Read reports", targets: [:api, :service_credential]}],
  resources: [%{key: :reports, path: "/reports", scopes: ["reports:view"]}],
  confidential_clients: [
    %{id: "6cdf8d24-b0a2-47db-a00b-4ba390900846",
      secret_env: "REPORT_CLIENT_SECRET", resource: "https://app.example.org/reports",
      scopes: ["reports:view"], grant_types: ["client_credentials"]}
  ]
```

Use a registered scope string directly in an API or MCP rule, such as
`access :index, scope: "reports:view", permission: "reports:view"`. Startup
validates the scope target. The service account key form offers scopes
registered for `:service_credential`, and the admin key form offers scopes
registered for `:admin_api_key`.

Valid scope targets are `:api`, `:mcp`, `:service_credential`, and
`:admin_api_key`. Use `:extra_oauth_scopes` and `:extra_oauth_resources` for
sibling contributions. Resources match exact paths under the configured issuer.
Set `private: %{oauth_target: :reports}` on a dedicated OAuth route to pin the
target. Skipping consent requires both a preregistered client with
`skip_consent` and a resource with `skip_consent?: true`. The built-in API
permits skipping consent by default.

Run the provisioning step after configuration changes. Provisioning rejects
conflicting client records. Boruta authenticates confidential clients, and
machine grants carry no user identity. A product endpoint that accepts machine
grants must verify the active client, audience, and scopes through token
introspection and enforce its own service authorization. Existing user routes
still require a user.

## MCP

```elixir
config :goodbase, GoodBase.MCP,
  components: [Reports.Tools],
  skills: [{:reports, "priv/skills"}, {:shared, "priv/skills"}],
  admin_server: :composite,
  admin_components: [Reports.AdminTools],
  admin_skills: {:reports, "priv/admin_skills"},
  request_timeout_ms: 30_000,
  middleware: [Reports.Metering]
```

The admin endpoint stays disabled without admin configuration. Adding admin
components or admin skills enables the default admin server, while an explicit
`admin_server: nil` disables it. Optional apps contribute through
`:extra_admin_mcp_components`, `:extra_mcp_skills`, `:extra_admin_mcp_skills`,
and `:extra_mcp_middleware`. Duplicate skill URIs within one audience stop
startup. `extra_services:` accepts Arbor service options.

Declare an access rule in the owning component for each prompt, data resource,
or resource template. Admin rules require `superadmin: true`. Listing filters
entries by the caller's scopes and permissions, and Goodbase refuses undeclared
entries.

```elixir
access "prompt:summary", kind: :prompt, scope: :read, permission: "reports:view"
access "reports://latest", kind: :resource, scope: :read, permission: "reports:view"
access "reports://daily/{id}", kind: :resource_template, scope: :read, permission: "reports:view"
```

Implement `GoodBase.MCP.Middleware.call(context, request, next)`. Call
`next.(request)` with any argument changes, or return a handler result to stop
dispatch. Middleware runs after access checks. Do not log raw arguments or
tokens.

## Notifications

Register modules that implement `GoodBase.Notifications.Channel` under
`GoodBase.Notifications, channels: [...]` or `:extra_notification_channels`.
Declare each additional delivery in the kind's `defaults` alongside `in_app`
and `email`. Custom adapters support `:immediate` and `:off`. Use the
notification ID as a provider idempotency key because PgFlow retries failed
jobs. Account preferences persist in the custom channel map and appear on the
notification settings page.

```elixir
config :goodbase, GoodBase.Notifications, channels: [GoodBase.Notifications.Channels.SMS]
config :goodbase, GoodBase.Notifications.Channels.SMS,
  template: "reports:alert", sender: {Reports.SMS, :send_alert}
```

Prefer a three-argument sender that receives the user, the rendered SMS body,
and the notification ID. Use that ID as a provider idempotency key in case a
worker stops before recording success. Two-argument senders receive the user
and body. The SMS template receives notification params along with
`notification.title`, `notification.body`, and `notification.path`. Set
`email_template` on the notification kind to replace the immediate notification
email. Goodbase still appends the account unsubscribe footer.

A kind with `scope: :system` targets users directly through
`GoodBase.Notifications.notify(nil, kind, user_ids)`. System notifications use
kind defaults across accounts, with no account permission, digest, or account
preference. Reserve them for installation-wide messages.

## Templates

Declare `account_scoped: true` only on templates that tenants may edit. Call
`GoodBase.Templates.save(key, attrs, scope, account_id: account.id)` and
`reset(key, scope, account_id: account.id)`. Both recheck `account:manage` and
the matching account. Global edits require a superadmin, and the legacy
`reset(key)` is for trusted application code. Mutations audit the template key
without logging template content. After commit, Goodbase evicts the changed
cache entry and emits `[:goodbase, :templates, :saved]` or
`[:goodbase, :templates, :reset]`.

Pass `account_id:` to `Templates.render/3` or `EmailTemplates.deliver/4`. Each
part resolves from the account override, then the global override, and then the
code default. Email options include `:from`, `:reply_to`, `:cc`, `:bcc`,
`:headers`, `:attachments`, and `:provider_options`. The same delivery options
work on `EmailTemplates.email/3`.

```elixir
config :goodbase, GoodBase.Templates, custom_filters: [Reports.LiquidFilters]
config :goodbase, GoodBase.EmailTemplates.Layout,
  default_template: {:reports, "priv/email/layout.html.liquid"},
  extra_assigns: %{"brand" => "Reports"}
config :goodbase, GoodBase.Templates.Kinds.Component, mdex_opts: [extension: [table: false]]
```

Liquid filters can also register under `:extra_template_filters`. Export only
safe filter functions. The layout source and extra assigns also accept
zero-arity module and function pairs. Slot-capable kinds implement
`supports_slot?/1` and return sanitized HTML under `:html` while keeping the
Liquid content marker.

Before rolling migrations back, export and remove account overrides, system
notifications, and custom channel data that the old schema cannot represent.

## Encryption at rest

`GoodBase.Vault` encrypts stored secrets per namespace. Operators configure and
rotate keys as [Encryption at rest (vault)](../core/platform-services.md#encryption-at-rest-vault)
describes. A user app declares its namespaces in a `GoodBase.Vault.Source`
module.

```elixir
defmodule MyApp.VaultNamespaces do
  @behaviour GoodBase.Vault.Source

  @impl true
  def namespaces do
    [
      [
        id: "my_app.api_tokens",
        required: :always,
        reencrypt: [{MyApp.Integrations.Connection, [:api_token]}]
      ]
    ]
  end
end

# config/user_app.exs
config :goodbase, GoodBase.Vault, sources: [MyApp.VaultNamespaces]
```

Name each namespace `<your_app>.<name>`. The first segment must not be a
Goodbase app name, an `:extra_vault_sources` key, or the first segment of a
plugin ID that declares namespaces. Never rename a namespace ID once data is
stored under it, because the vault binds the ID into every ciphertext.
Namespace declarations support these keys:

* `:required` accepts `:always`, `:never` as the default, or `{module, function}`
  naming a zero-arity function called once at boot. A required namespace
  without a key stops boot.
* `:key` accepts `:derived` as the default, or `:dedicated`.
* `:key_source` accepts `{module, opts}` for a custom `GoodBase.Vault.KeySource`.
* `:reencrypt` accepts the `{schema, [field]}` pairs that rotation rewrites, or
  a `GoodBase.Vault.Reencryptor` module for values outside those schemas.
  Rotation and `vault_status` skip any namespace without `:reencrypt`.
* `:check_only` accepts `true` for a key the vault checks at boot without
  encrypting with it.

Store the value in a `:binary` column with an encrypted Ecto type.
`GoodBase.Vault.Encrypted.Map` stores a map as encrypted JSON the same way.

```elixir
# migration
add :api_token, :binary

# schema
field :api_token, GoodBase.Vault.Encrypted.Binary,
  namespace: "my_app.api_tokens",
  redact: true
```

Writing raises when the namespace has no active key, so the vault never stores
a value in plain text. Reading raises when no key in the keyring matches the
value. Use `GoodBase.Vault.encrypt/2` and `decrypt/2` for values outside Ecto.

Production needs no `config/user_app.runtime.exs` entry, because the vault
derives a key from `GOODBASE_VAULT_KEY`. Dev and test need a fixed key in
`config/user_app.dev.exs` and `config/user_app.test.exs`. List only your own
namespaces. Upstream apps set theirs under `config :goodbase,
:extra_vault_ciphers`, which your map does not replace. An entry in your map
takes precedence over an upstream entry for the same namespace.

```elixir
# config/user_app.dev.exs; put test keys in config/user_app.test.exs
config :goodbase, GoodBase.Vault,
  namespaces: %{
    "my_app.api_tokens" => [
      ciphers: [
        default: {GoodBase.Vault.Ciphers.AESGCM, key: :crypto.hash(:sha256, "my_app dev api tokens")}
      ]
    ]
  }
```

The first cipher is active. To try a rotation locally, add the new key first
and keep the old one after it.

Ciphertexts are random, so the vault cannot find a row by its secret value.
Look rows up by another column, such as a public token prefix or ID.

Test with `use GoodBase.VaultCase, async: false`. `declare/1` registers
namespaces, `put_vault_config/1` and `put_os_env/2` set keys, `key/1` and
`encoded_key/1` give fixed keys, and `load_vault!/0` applies the changes.

### Custom key sources

A namespace resolves keys from four sources in order:

1. Dev and test config from `config :goodbase, GoodBase.Vault, namespaces:` or an upstream `:extra_vault_ciphers` entry.
2. `GOODBASE_VAULT_KEY_<NS>`.
3. The key derived from `GOODBASE_VAULT_KEY`.
4. The namespace's `:key_source`.

The first source that returns a key supplies the active key, and the remaining
sources only decrypt. Declare `key: :dedicated` with a `:key_source`, or the
derived key stays active whenever `GOODBASE_VAULT_KEY` is set.

A `GoodBase.Vault.KeySource` returns the namespace's keys. The vault calls
`fetch/2` once per boot or `GoodBase.Vault.reload/0`, never per value. Return
`:unset` when nothing is configured and `{:error, message}` when the source is
configured but broken. Boot stops on an error. Keep key material out of the
error message.

```elixir
defmodule MyApp.Vault.FileKey do
  @behaviour GoodBase.Vault.KeySource

  alias GoodBase.Vault.Keyring

  @impl true
  def fetch(namespace, opts) do
    path = Keyword.fetch!(opts, :path)

    case File.read(path) do
      {:ok, <<_::256>> = key} -> {:ok, [Keyring.aes_key(namespace.id, key, :active, __MODULE__)]}
      {:ok, _other} -> {:error, "#{path} must hold exactly 32 bytes"}
      {:error, :enoent} -> :unset
      {:error, reason} -> {:error, "#{path} could not be read (#{reason})"}
    end
  end
end

# in the declaration
key: :dedicated,
key_source: {MyApp.Vault.FileKey, path: "/run/secrets/my_app_api_tokens"}
```

For a data key wrapped by a KMS, use the envelope source with a
`GoodBase.Vault.KMS` adapter. Core ships only the behaviour, so the adapter
lives in your app or a plugin. The variable named by `env:` holds the
base64-encoded wrapped key, and `env <> "_PREVIOUS"` holds a decrypt-only key
during rotation. The envelope source passes `context:` to `unwrap/2` with
`namespace` added.

```elixir
key: :dedicated,
key_source:
  {GoodBase.Vault.KeySources.Envelope,
   env: "MY_APP_API_TOKENS_WRAPPED_KEY", kms: MyApp.KMS, context: %{key_id: "alias/my-app"}}
```

```elixir
defmodule MyApp.KMS do
  @behaviour GoodBase.Vault.KMS

  @impl true
  def unwrap(wrapped, %{namespace: namespace, key_id: key_id}) do
    # MyApp.KMSClient stands for your provider's client.
    case MyApp.KMSClient.decrypt(key_id, wrapped, encryption_context: %{"namespace" => namespace}) do
      {:ok, <<_::256>> = key} -> {:ok, key}
      _other -> {:error, :unwrap_failed}
    end
  end
end
```

Return an atom as the error reason. The vault shows an atom in the boot error
and hides any other term. Bind the namespace as the KMS encryption context
where the provider supports it, so a wrapped key unwraps only for its own
namespace.

AES-256-GCM and HKDF/HMAC-SHA256, which the vault uses, are already
quantum-safe at these key sizes. The TLS session to the KMS may not be. Anyone
who records a classical TLS session today could recover the unwrapped data key
later. A KMS adapter should require hybrid post-quantum key exchange, such as
ML-KEM with `X25519MLKEM768`, where the provider offers it.

AES-GCM uses a random 96-bit nonce, so one key should encrypt well under
2^32 values. Each namespace has its own key, and a rotation starts a new key,
which resets the count. Rotate a namespace before it nears that count.

## Package workload selection

A library dependency has no umbrella startup callback, so let the host start
each long-lived service. Declare a `:workload_source` with
`%{module: MyApp.Workloads}`. Its `workloads/0` callback returns exact OTP
keys, such as `[:reports, {:reports, :exports}]`. A named key alone never
creates the bare selector. Resolve pool names from configuration without
starting processes, and keep local workload selections out of the package
manifest.

A `:pgflow_group` takes `%{module: MyApp.Jobs, workload: {:reports, :exports}}`.
Its `definitions/0` callback returns all three lists, such as
`%{jobs: [{MyApp.Export, [scope: :installation]}], flows: [], dynamic: []}`.
Use `GoodBase.PgFlow.PluginGroup` for the checked perform callback and each
flow step. Producers can enqueue jobs on nodes that select no consumer. Start
dynamic jobs through `GoodBase.PgFlow.start_plugin_worker/3` using the owner,
group, and declared module. Jobs that share `{:goodbase, :pgflow}` use the
core executor without declaring another core workload.

For a node-local service, register `:runtime` with
`%{supervisor: MyApp.Service, scope: :node, workload: :reports, startup: :required}`.
Only a selected installation node child can set `startup: :required`. Omit
`workload` for a prerequisite that runs on every node, such as Analytics
identity tracking. For services that require the web app, set `:placements` on
the plugin's `:extra_plugins` or `:admitted` record as a map from the runtime
key to `:core` or `:web`. Setting legacy `:placements` under
`GoodBase.Plugins.Runtime` raises an error at boot. The readiness endpoint
checks the repo and selected required children, and it can report healthy
before postdeploy completes.
