# Platform extensions

Put application config in `config/user_app.exs` and runtime secrets in the environment. Optional apps register keyed entries under the matching `:extra_*` setting. A key set to `false` removes the contribution. Restart after catalog or MCP configuration changes.

## Installation catalogs

Keep these lists or move an entry to the corresponding host contribution
using the [ID map and provider setup](extensibility-registries.md#installation-catalogs).
Names omit `GoodBase.` and use `Module[:option]` under `:goodbase`.

| Existing config and named extras | Retained reader | Hook key and conflicts |
| --- | --- | --- |
| `Notifications[:sources]`, `:extra_notification_sources` | `Notifications.Catalog.sources/0` | `notifications.sources` rejects repeated built-ins and duplicate notification kind names. |
| `Notifications[:channels]`, `:extra_notification_channels` | `Notifications.Catalog.adapters/0`, `channels/0` | `notifications.channels` rejects duplicate channel keys, including built-ins. |
| `Templates[:kinds]`, `:extra_template_kinds` | `Templates.Catalog.kinds/0` | `templates.kinds` rejects repeated built-ins and duplicate kind keys. |
| `Templates[:sources]`, `:extra_template_sources`, `EmailTemplates[:sources]`, `:extra_email_template_sources` | `Templates.Catalog.sources/0` | Both source families use `templates.sources`. Legacy module repeats collapse. A native overlap or duplicate template key fails. |
| `Templates[:custom_filters]`, `:extra_template_filters` | `Templates.Liquid.validate_filters!/0` | `templates.filters` accepts trusted modules. Duplicate exported function names with the same arity fail validation. |

Remove the original entry from every applicable list in the deployment
that adds its replacement. Boot rejects duplicate contributions and
overlapping modules or keys. Bridges declare the original module and
callback in `Handler.legacy` (respectively `kinds`, `key`, `key` and
`templates` in the first four rows). The catalog chooses registered implementations.
Delivery, rendering, Liquid filters, OAuth provisioning and MCP dispatch
retain their own APIs and validation.

## Rolling back schema changes

Back up account and user metadata and channel settings before rolling back. Pause writes and delivery workers. Older schemas require a tenant for every notification, at least one built-in delivery, built-in preferences only, globally unique template keys and saved view page names matching `^[a-z][a-z_]{0,62}$`. Export and reconcile incompatible rows first. PostgreSQL rejects the rollback if a restored constraint would discard or invalidate data. Dropping the added columns also removes any metadata and channel delivery history they contain.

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

Use a registered string directly in an API or MCP rule, for example `access :index, scope: "reports:view", permission: "reports:view"`. Startup validates the target. The service account key form offers scopes registered for `:service_credential`, and the admin key form offers those for `:admin_api_key`.

Scope targets are `:api`, `:mcp`, `:service_credential` and `:admin_api_key`. Use `:extra_oauth_scopes` and `:extra_oauth_resources` for sibling contributions. Resources use exact paths under the configured issuer. Use `private: %{oauth_target: :reports}` on a dedicated OAuth route to pin the target. Consent skipping requires both a preregistered client with `skip_consent` and a resource with `skip_consent?: true` (the built-in API permits this by default).

Run the existing provisioning step after configuration changes. Conflicting client records are rejected. Boruta authenticates the confidential client. Machine grants carry no user identity. A product endpoint accepting them must verify the active client, audience and scopes via token introspection and supply its own service authorization. Existing user routes continue to require a user.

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

The admin endpoint stays disabled without admin configuration. Admin components and skills can enable the default admin server. An explicit `admin_server: nil` disables it. Use `:extra_admin_mcp_components`, `:extra_mcp_skills`, `:extra_admin_mcp_skills` and `:extra_mcp_middleware` for optional apps. Duplicate skill URIs within an audience stop startup. `extra_services:` takes Arbor service options.

Declare an access rule in the owning component for each prompt, data resource or resource template. Admin rules require `superadmin: true`. Listing filters entries by the caller's scopes and permissions. Undeclared entries are refused.

```elixir
access "prompt:summary", kind: :prompt, scope: :read, permission: "reports:view"
access "reports://latest", kind: :resource, scope: :read, permission: "reports:view"
access "reports://daily/{id}", kind: :resource_template, scope: :read, permission: "reports:view"
```

Implement `GoodBase.MCP.Middleware.call(context, request, next)`. Call `next.(request)` with any argument changes or return the handler result to stop dispatch. Middleware runs after access checks. Do not log raw arguments or tokens.

## Notifications

Register modules implementing `GoodBase.Notifications.Channel` via `GoodBase.Notifications, channels: [...]` or `:extra_notification_channels`. Declare each additional delivery in the kind's `defaults` alongside `in_app` and `email`. Custom adapters support `:immediate` and `:off`. Use the notification ID as a provider idempotency key because PgFlow retries failed jobs. Account preferences persist in the custom channel map and appear on notification settings.

```elixir
config :goodbase, GoodBase.Notifications, channels: [GoodBase.Notifications.Channels.SMS]
config :goodbase, GoodBase.Notifications.Channels.SMS,
  template: "reports:alert", sender: {Reports.SMS, :send_alert}
```

Prefer a three-argument sender receiving the user, rendered SMS body and notification ID. Use the ID as a provider idempotency key in case a worker stops before recording success. Two-argument senders still receive the user and body. The template gets notification params and `notification.title`, `notification.body`, and `notification.path`. Set `email_template` on the kind to replace the immediate notification email. The account unsubscribe footer is still appended.

A kind with `scope: :system` targets users directly via `GoodBase.Notifications.notify(nil, kind, user_ids)`. System notifications use kind defaults across accounts, with no account permission, digest or account preference. Use them only for installation-wide messages.

## Templates

Declare `account_scoped: true` only on templates tenants may edit. Use `GoodBase.Templates.save(key, attrs, scope, account_id: account.id)` and `reset(key, scope, account_id: account.id)`. Both recheck `account:manage` and the matching account. Global edits require a superadmin. The legacy `reset(key)` is for trusted application code. Mutations audit the template key without content. After commit they evict the changed cache entry and emit `[:goodbase, :templates, :saved]` or `[:goodbase, :templates, :reset]`.

Pass `account_id:` to `Templates.render/3` or `EmailTemplates.deliver/4`. Each part resolves from the account override, global override and then the code default. Email options include `:from`, `:reply_to`, `:cc`, `:bcc`, `:headers`, `:attachments` and `:provider_options`. The same delivery options work on `EmailTemplates.email/3`.

```elixir
config :goodbase, GoodBase.Templates, custom_filters: [Reports.LiquidFilters]
config :goodbase, GoodBase.EmailTemplates.Layout,
  default_template: {:reports, "priv/email/layout.html.liquid"},
  extra_assigns: %{"brand" => "Reports"}
config :goodbase, GoodBase.Templates.Kinds.Component, mdex_opts: [extension: [table: false]]
```

Liquid filters may also register under `:extra_template_filters`. Export only safe filter functions. The layout source and extra assigns also accept zero-arity module/function pairs. Slot-capable kinds implement `supports_slot?/1` and return sanitized HTML under `:html`, preserving the Liquid content marker.

Before rolling migrations back, export and remove new account overrides, system notifications and custom channel data that the old schema cannot represent.

## Encryption at rest

`GoodBase.Vault` encrypts stored secrets per namespace. Operators set the keys
and rotate them as the README's "Encryption at rest (vault)" section
describes. A user app declares its namespaces in a `GoodBase.Vault.Source`.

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

Name namespaces `<your_app>.<name>`. The first segment must not be a Goodbase
app name, an `:extra_vault_sources` key or the first segment of a plugin ID
that declares namespaces. Never rename an ID once data is stored under it. The
ID is bound into every ciphertext. The declaration keys are:

* `:required`: `:always`, `:never` (the default), or `{module, function}`
  naming a zero-arity function called once at boot. A required namespace
  without a key stops boot.
* `:key`: `:derived` (the default) or `:dedicated`.
* `:key_source`: `{module, opts}` for a custom `GoodBase.Vault.KeySource`.
* `:reencrypt`: the `{schema, [field]}` pairs that rotation rewrites, or a
  `GoodBase.Vault.Reencryptor` module for values outside those schemas.
  Rotation and `vault_status` skip a namespace without it.
* `:check_only`: `true` for a key the vault checks at boot but never encrypts
  with.

Store the value in a `:binary` column with an encrypted Ecto type.
`GoodBase.Vault.Encrypted.Map` stores a map as encrypted JSON the same way.

```elixir
# migration
add :api_token, :binary
add :api_token_hmac, :binary

# schema
field :api_token, GoodBase.Vault.Encrypted.Binary,
  namespace: "my_app.api_tokens",
  redact: true

field :api_token_hmac, :binary
```

Writing raises when the namespace has no active key, so a value is never
stored in plain text. Reading raises when no key in the keyring matches the
value. Use `GoodBase.Vault.encrypt/2` and `decrypt/2` for values outside Ecto.

Production needs no `config/user_app.runtime.exs` entry, because the namespace
gets a key derived from `GOODBASE_VAULT_KEY`. Dev and test need a fixed key in
`config/user_app.dev.exs` and `config/user_app.test.exs`. `namespaces:` is a
map, and a later config file replaces a map instead of merging it, so repeat
every upstream entry from `dev.exs` or `test.exs`, such as
`"webhooks.signing_secrets"`, in your map.

```elixir
# config/user_app.dev.exs; do the same in user_app.test.exs from test.exs
config :goodbase, GoodBase.Vault,
  namespaces: %{
    "my_app.api_tokens" => [
      ciphers: [
        default: {GoodBase.Vault.Ciphers.AESGCM, key: :crypto.hash(:sha256, "my_app dev api tokens")}
      ]
    ],
    # copied from config/dev.exs
    "webhooks.signing_secrets" => [ciphers: [default: {GoodBase.Vault.Ciphers.AESGCM, key: ...}]]
  }
```

The first cipher is active. To try a rotation locally, add the new key first
and keep the old one after it.

Ciphertexts are random, so a column found by its secret value needs a lookup
column. `GoodBase.Vault.hmac("my_app.api_tokens", token)` returns a
deterministic HMAC-SHA256 under a key derived from the namespace's active key.
It changes when the active key changes, and the generic re-encryption does not
recompute it. A namespace with a lookup column should use a
`GoodBase.Vault.Reencryptor` module that rewrites the ciphertext and the HMAC
together.

Test with `use GoodBase.VaultCase, async: false`. `declare/1` registers
namespaces, `put_vault_config/1` and `put_os_env/2` set keys, `key/1` and
`encoded_key/1` give fixed keys, and `load_vault!/0` applies the changes.

### Custom key sources

A namespace's keys come from, in order, `config :goodbase, GoodBase.Vault,
namespaces:`, `GOODBASE_VAULT_KEY_<NS>`, the key derived from
`GOODBASE_VAULT_KEY`, then its `:key_source`. The first with a key supplies the
active key, and the rest only decrypt. Declare `key: :dedicated` with a
`:key_source`, or the derived key stays active whenever `GOODBASE_VAULT_KEY` is
set.

A `GoodBase.Vault.KeySource` returns the namespace's keys. The vault calls
`fetch/2` once per boot or `GoodBase.Vault.reload/0`, never per value. Return
`:unset` when nothing is configured and `{:error, message}` when the source is
configured but broken. Boot stops on an error. The message must not contain key
material.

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
base64-encoded wrapped key, and `env <> "_PREVIOUS"` holds a decrypt-only one
during a rotation. `context:` is passed to `unwrap/2` with `namespace` added.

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
later. A KMS adapter should require hybrid post-quantum key
exchange (ML-KEM, such as `X25519MLKEM768`) to the KMS where the provider
offers it.

AES-GCM uses a random 96-bit nonce, so one key should encrypt well under about
2^32 values. Each namespace has its own key, and a rotation starts a new key,
which resets the count. Rotate a namespace before it nears that count.

## Package workload selection

A library dependency has no umbrella startup callback. Let the host start
each long-lived service. Declare a `:workload_source` with
`%{module: MyApp.Workloads}`. Its `workloads/0` returns exact OTP keys, for
example `[:reports, {:reports, :exports}]`. A named key alone never creates
the bare selector. Resolve pool names from configuration without starting
processes. Keep local selections out of the package manifest.

A `:pgflow_group` takes `%{module: MyApp.Jobs, workload: {:reports, :exports}}`.
Its `definitions/0` returns all three lists, for example
`%{jobs: [{MyApp.Export, [scope: :installation]}], flows: [], dynamic: []}`.
Use `GoodBase.PgFlow.PluginGroup` for the checked perform callback and each
flow step. Producers can enqueue on nodes that select no consumer. Start
dynamic jobs through `GoodBase.PgFlow.start_plugin_worker/3` using the
owner, group and declared module. Jobs sharing `{:goodbase, :pgflow}`
use the Core executor without declaring another Core workload.

For a node-local service register `:runtime` with
`%{supervisor: MyApp.Service, scope: :node, workload: :reports, startup: :required}`.
Only a selected installation node child can be required. Omit workload for
a prerequisite on every node, such as Analytics identity tracking. Use the host's
`GoodBase.Plugins.Runtime` placements map keyed by `{plugin_id, key}`
for services that require Web. The readiness endpoint checks the repo and
selected required children and can become healthy before postdeploy.
