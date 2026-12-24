# Webhooks

`apps/goodbase_webhooks` is optional. It delivers your app's events to each
account's HTTPS endpoints, signed per
[Standard Webhooks](https://www.standardwebhooks.com), with retries, a delivery
log, and redelivery. Accounts manage endpoints from a settings page, the JSON
API, and MCP tools. You declare event types and call `emit`, with no delivery
code to write.

### Turning it on

Nothing is exposed until you turn it on. Add these lines to
`config/user_app.exs` with your own sources (`config/config.exs` has them
commented out):

```elixir
config :goodbase, :extra_permission_features, webhooks: GoodBase.Webhooks.Permissions
config :goodbase, :extra_notification_sources, webhooks: GoodBase.Webhooks.NotificationSource
config :goodbase_webhooks, GoodBase.Webhooks, sources: [MyApp.Webhooks.Orders]
```

Also add the `dashboard_nav` item listed below them in `config/config.exs`.
Using `:extra_permission_features` and `:extra_notification_sources` merges by
key without replacing your product's own `features:` or `sources:` lists.
Webhooks stores signing secrets in the vault namespace
`"webhooks.signing_secrets"`. In production, set `GOODBASE_VAULT_KEY`
(`openssl rand -base64 32`). When webhooks is enabled, a release without a key
for that namespace refuses to start. Dev and test use fixed keys from `dev.exs`
and `test.exs`. See
[Encryption at rest (vault)](../core/platform-services.md#encryption-at-rest-vault).

Next, mount the routes in your routers:

```elixir
# MyAppWeb.Router (use GoodBaseWeb.BrowserRouter)
import GoodBaseWeb.Webhooks.Routes

account_scope MyAppWeb do
  webhook_routes()
end

# MyAppWeb.ApiRouter (use GoodBaseWeb.ApiRouter), at the top level
import GoodBaseWeb.Webhooks.Routes
webhook_api_routes()
```

A product with no routers yet needs only those lines inside a module that uses
`GoodBaseWeb.BrowserRouter` or `GoodBaseWeb.ApiRouter`, named in
`config :goodbase_web, :browser_router` and `:api_router`. The settings page is
at `/dashboard/accounts/<slug>/webhooks`. Mounting API routes without the
feature in the permission catalog stops the app at boot and prints the missing
permission name.

| Permission | Default roles | Allows |
|------------|---------------|--------|
| `webhooks:view` | Admin | Seeing endpoints, event types, and deliveries |
| `webhooks:manage` | Admin | Creating, changing, and deleting endpoints, revealing and rotating secrets, test sends, and redelivery |

Accounts created before you turned webhooks on get the permissions from a data
migration in your app (see
[Giving a new permission to existing roles](../auth/authentication.md#giving-a-new-permission-to-existing-roles)):

```elixir
def up do
  GoodBase.Authorization.grant_to_template_roles("admin", ["webhooks:view", "webhooks:manage"])
end
```

### Declaring event types

A source module in your app names a group of event types. Each type defines a
sample payload, which test sends deliver and the event type list displays:

```elixir
defmodule MyApp.Webhooks.Orders do
  @behaviour GoodBase.Webhooks.Source
  alias GoodBase.Webhooks.EventType

  def key, do: "orders"
  def name, do: "Orders"

  def types do
    [
      %EventType{
        name: "orders:paid",
        label: "Order paid",
        description: "An order's payment succeeded.",
        sample: %{"order_id" => "ord_123", "total_cents" => 4200}
      }
    ]
  end
end
```

Type names start with the source's key and a colon. The app validates the
catalog at boot and refuses to start on a duplicate name or a name outside its
source. An endpoint subscribes to exact names or to a whole source as
`"orders:*"`. `GoodBase.Webhooks.Example` is enabled in dev and test so a fresh
clone can send `example:ping` from the settings page.

### Emitting

Call `GoodBase.Webhooks.emit/4` inside the transaction of the change it reports
so a rollback sends nothing:

```elixir
Repo.transaction(fn ->
  order = Repo.update!(Order.paid_changeset(order))
  {:ok, _} = GoodBase.Webhooks.emit(order.account_id, "orders:paid", %{"order_id" => order.id})
  order
end)
```

`data` must be a string-keyed map. A type outside the catalog raises
`ArgumentError`, and a body over 256 KB returns `{:error, :payload_too_large}`.
When no endpoint subscribes, `emit/4` writes nothing and returns `{:ok, nil}`.

### What a receiver gets

Each delivery is a `POST` with this JSON body, sent byte for byte the same on
every attempt:

```json
{"id": "<event id>", "type": "orders:paid", "occurred_at": "2026-12-10T09:00:00Z",
 "account": "<account slug>", "data": {"order_id": "ord_123"}}
```

Each request includes `webhook-id` (the event ID), `webhook-timestamp` (Unix
seconds), `webhook-signature`, and `content-type: application/json`. Receivers
should deduplicate on `webhook-id` and must not rely on delivery order.

The signature is `v1,` followed by the base64 HMAC-SHA256 of
`"<webhook-id>.<webhook-timestamp>.<body>"`, keyed by the base64 part of the
`whsec_` secret. During a rotation, the header holds two signatures separated
by a space, and receivers should accept either. In Elixir:

```elixir
def verify?(conn, raw_body, "whsec_" <> secret) do
  [id] = Plug.Conn.get_req_header(conn, "webhook-id")
  [timestamp] = Plug.Conn.get_req_header(conn, "webhook-timestamp")
  [header] = Plug.Conn.get_req_header(conn, "webhook-signature")

  expected =
    :crypto.mac(:hmac, :sha256, Base.decode64!(secret), "#{id}.#{timestamp}.#{raw_body}")
    |> Base.encode64()

  header
  |> String.split(" ")
  |> Enum.any?(&Plug.Crypto.secure_compare(&1, "v1," <> expected))
end
```

Also reject any timestamp more than a few minutes old. The
[Standard Webhooks libraries](https://github.com/standard-webhooks/standard-webhooks/tree/main/libraries)
handle this verification in most languages.

### Retries and disabling

A 2xx response succeeds. Any other status, redirect, or timeout retries after
about 5 seconds, 5 minutes, 30 minutes, 2 hours, 5 hours, 10 hours, and 10
hours, and the delivery fails after its eighth attempt. A longer `Retry-After`
header wins, up to 10 hours. Each endpoint retries independently, so a failing
endpoint never delays another.

When an endpoint answers `410` or fails every delivery for 5 days, GoodBase
turns it off and notifies members who hold `webhooks:manage`. Turning the
endpoint back on sends its pending deliveries immediately. You can redeliver
any delivery from the log, the API, or MCP. Retention deletes events older than
30 days along with their deliveries (`retention_days:` in the
`GoodBase.Webhooks` config).

Endpoint URLs must be public HTTPS. GoodBase refuses private, loopback,
link-local, and metadata addresses when you save the URL and again, after DNS
resolution, before sending each request. Dev and test allow `localhost` and
`127.0.0.1` through `allow_hosts:`.

### API and MCP tools

Once mounted, `/api/v1` exposes twelve operations tagged `Webhooks` in the
OpenAPI document: event types, endpoints (list, get, create, update, delete,
secret, rotate, test), and deliveries (list, get, redeliver). Revealing a
secret requires `api:write`. Service accounts can call these operations with
`webhooks:view` and `webhooks:manage` once you add those names to
`external_permissions`. A key for a service account with `webhooks:manage` can
reveal and rotate signing secrets, so if one leaks, revoke the key and rotate
the endpoints' secrets too. The CLI wraps these operations as
`webhook-endpoints`, `webhook-deliveries`, and `webhook-event-types`.

For MCP, register `GoodBase.Webhooks.MCP.EndpointTools` and
`GoodBase.Webhooks.MCP.DeliveryTools` (or only `DeliveryTools` for an agent
that may read and redeliver without changing endpoints) under
`config :goodbase, :extra_mcp_components` or in your server's `components:`. If
you have no MCP server of your own, point `config :goodbase, GoodBase.MCP, server:`
at `GoodBase.Webhooks.MCP.Server`. `create_webhook_endpoint` returns the new
secret once, and no other tool returns a secret.

### Rotating keys

Rotate an endpoint's signing secret from its page, the API, or MCP. The old
secret keeps signing alongside the new one for 24 hours so receivers can switch
without missing events.

A vault key encrypts secrets at rest. Rotate it with the vault's
[rotation steps](../core/platform-services.md#rotating-a-key), using
`GoodBase.Release.vault_reencrypt("webhooks.signing_secrets")` or
`mix goodbase.vault.reencrypt --namespace webhooks.signing_secrets`. To test
rotation in dev, set the namespace's `ciphers:` in `config/user_app.dev.exs`
with the new key first and the key from `dev.exs` after it, then run the Mix
task.

### Inbound webhooks

`apps/goodbase_webhooks` also receives webhooks from external services,
independent of outbound webhooks. Superadmins manage installation-wide
endpoints at `/admin/inbound-webhooks` and `/api/v1/admin/inbound-webhooks/*`.
Each endpoint gets an opaque URL (`/webhooks/in/whin_<random>`) and an
encrypted signing secret that GoodBase generates or that you paste from an
external provider.

Turn it on in `config/user_app.exs`:

```elixir
config :goodbase_webhooks, GoodBase.Webhooks.Inbound,
  handlers: [MyApp.Webhooks.Resend]

config :goodbase_web, :webhook_receiver_plug, GoodBaseWeb.Webhooks.Inbound.Plug

config :goodbase_web, :admin_nav,
  system: [
    items: [
      inbound_webhooks: [label: "Inbound webhooks", path: "/admin/inbound-webhooks"]
    ]
  ]
```

Mount the route macros in your routers:

```elixir
# MyAppWeb.Router
account_scope MyAppWeb do
  account_inbound_webhook_routes()
  webhook_routes()
end

admin_scope MyAppWeb.Admin do
  inbound_webhook_admin_routes()
end

# MyAppWeb.ApiRouter
inbound_webhook_api_routes()
account_inbound_webhook_api_routes()
```

To enable account-scoped inbound receivers at
`/dashboard/accounts/<slug>/webhooks/inbound` and
`/api/v1/inbound-webhooks/*`, register `GoodBase.Webhooks.Inbound.Permissions`
under `config :goodbase, :extra_permission_features` (or add it to
`config :goodbase, GoodBase.Authorization, features: [...]`). That grants
`inbound_webhooks:view` and `inbound_webhooks:manage` to Owner and Admin by
default and never to Member. Opt handlers in with `scope: :account` or
`scope: :both` (omitted `scope:` defaults to `:installation`), and add the
dashboard sidebar item. Mount `account_inbound_webhook_routes()` before
`webhook_routes()` when both are present so `/webhooks/inbound` matches ahead
of `/webhooks/:id`. Account-capable handlers must scope their domain lookups
and writes to `event.account_id`, including on replay.

The CLI exposes `account-inbound-webhook-handlers`,
`account-inbound-webhook-endpoints`, and `account-inbound-webhook-events`
alongside the superadmin commands. `account-inbound-webhook-endpoints` also
provides `grants`, `bind`, and `revoke-grant` for action endpoints (described
below).

Write one handler module per integration. Keep all integration-specific logic
in that module:

```elixir
defmodule MyApp.Webhooks.Resend do
  use GoodBase.Webhooks.Inbound.Handler,
    key: "resend",
    name: "Resend",
    description: "Email delivery and bounce events."

  @impl true
  def handle_event(%{event_type: "email.bounced", payload: payload}) do
    MyApp.Mail.mark_bounced(payload["data"]["to"])
    :ok
  end

  def handle_event(_event), do: :ignore
end
```

`verifier:` defaults to `:standard_webhooks`. Built-in options are
`:standard_webhooks`, `{:hmac_sha256, header: "...", prefix: "...", encoding: :hex | :base64, timestamp_header: "..."}`,
`:bearer`, `{:header_secret, header: "..."}`, `:custom` (implement `verify/3`),
and `:configurable` (the operator picks a built-in verifier per endpoint in the
UI or API). Optional callbacks `extract_metadata/2` and `handle_challenge/3`
let a handler extract custom event IDs and types or answer synchronous
handshake probes before queueing.

GoodBase stores accepted requests in `inbound_webhook_events` with atomic
`(endpoint_id, external_id)` deduplication, strips sensitive headers, and
processes events asynchronously in `ProcessJob` with backoff retries and manual
replay. Rejected requests (bad signature, stale timestamp, disabled or unknown
token, oversized body, or rate-limited) write nothing to Postgres and emit
`[:goodbase_webhooks, :inbound, :rejected]` telemetry to `/admin/debug-log`.
Rate limits use `:inbound_webhook_ip` (300 per minute) and
`:inbound_webhook_endpoint` (120 per minute) under `GoodBase.RateLimit` and can
be overridden in config.

### Jido actions as inbound handlers

A Jido action can act as an inbound handler without a second module. Add
`use GoodBase.Webhooks.Inbound.Action` after `use Jido.Action` and register the
module in `handlers:` like any other handler:

```elixir
defmodule MyApp.Webhooks.CreateContact do
  use Jido.Action,
    name: "create_contact",
    description: "Create a contact",
    schema: [
      email: [type: :string, required: true],
      name: [type: :string, required: true]
    ]

  use GoodBase.Webhooks.Inbound.Action,
    key: "create_contact",
    scope: :account,
    verifier: :bearer,
    permissions: ["contacts:create"]

  @impl Jido.Action
  def run(params, context) do
    MyApp.Contacts.create(context.scope, params)
  end
end
```

Webhooks does not depend on Jido. A product that registers an action adds
`{:jido_action, "~> 2.4"}` to its own app (the Routines plugin already brings
it). Products that only use `Inbound.Handler` modules need neither Jido nor
Routines.

**Input.** By default, the action receives the top-level JSON fields its schema
declares, under the schema's own key types. Undeclared fields are dropped and
absent ones stay absent so Jido applies defaults and required checks. The body
must be a JSON object, and `schema: []` receives `%{}`. Catalog validation at
startup rejects actions without a description, along with schemas GoodBase
cannot map safely: wildcard keys, top-level unions, opaque schemas, plain JSON
Schema maps, and keys declared both as atom and string. Adding a transform does
not make such a schema acceptable.

When a provider's payload has another shape, add `transform/1` to the same
module. It receives the stored event and returns `{:ok, params}`, `:ignore`, or
`{:error, reason}`:

```elixir
@impl GoodBase.Webhooks.Inbound.Action
def transform(%{event_type: "contact.created", payload: %{"properties" => fields}})
    when is_map(fields) do
  {:ok, %{email: fields["email"], name: fields["fullName"]}}
end

def transform(%{event_type: "contact.created"}), do: {:error, :invalid_contact}
def transform(_event), do: :ignore
```

The result may contain only declared keys in their declared types, and anything
else fails the event permanently. Keep transforms free of writes and external
calls, because retries and replays run the current transform against the
original payload.

**Identity.** The endpoint, never the payload, decides whose authority the
action uses:

- An account action runs as a service account in the endpoint's account, with
  `context.scope` for that identity limited to the action's `permissions:`.
  List only service-safe permissions. Each permission must appear in the
  permission catalog and in
  `config :goodbase, GoodBase.ServiceAccounts, safe_permissions: [...]`, and
  the account action must declare at least one. `external_permissions` does not
  apply here because it covers only requests with an API key. Register the
  execution resolver so attempts can load that scope:

```elixir
config :goodbase, GoodBase.ServiceAccounts,
  resolvers: [inbound_webhooks: GoodBase.Webhooks.Inbound.ExecutionResolver]
```

- An installation action (`scope: :installation`, with no `permissions:`) runs
  with `context.scope` set to `nil`. Configuring its endpoint grants none of
  the superadmin's privileges.

Both receive `context.webhook` with `event_id`, `endpoint_id`, `external_id`,
`event_type`, and `received_at`. Actions shared with other callers must work
without `context.webhook`.

**Grants.** Creating an account action endpoint requires `service_account_id`
and binds a grant, an immutable record of the service account, its generation,
and the action's permissions. The member must hold `inbound_webhooks:manage`,
`service_accounts:view`, `service_accounts:delegate`, and every permission the
action declares, and the service account must hold those permissions too. An
endpoint can be enabled only while it has an unrevoked current grant.

Each accepted event keeps the grant it arrived under, and every attempt,
including replay, re-checks that grant. Rebinding the endpoint to another
service account affects only new deliveries, and earlier events never run as
the new identity. Revoking a grant requires a reason and cannot be undone, and
revoking the current grant also disables the endpoint. Events under a revoked
grant fail instead of retrying, and replay refuses them. Revealing or rotating
the endpoint secret and replaying an event require the same delegation rights
as binding. The endpoint page and the API
(`GET` and `POST /api/v1/inbound-webhooks/endpoints/:endpoint_id/grants`,
`POST /api/v1/inbound-webhooks/endpoints/:endpoint_id/grants/:grant_id/revoke`)
show and manage grants.

**Retries and effects.** Webhooks owns retries. The action runs with Jido's
retries and timeout disabled, and GoodBase refuses Jido directives. Invalid
input, authorization failures, and stale grants fail permanently, while other
errors back off and retry. Deduplication does not make effects exactly-once,
because a worker can stop after a write and before recording success. Make
writes idempotent, for example keyed on `context.webhook.event_id`.

**Keys and MCP.** The handler `key` names the integration on stored endpoints
and events. Give a new action a new key, because repurposing a legacy handler's
key would run the action against retained events accepted without a grant,
which then fail. Registering an inbound action does not expose it over MCP.
Routines discovers actions only under its configured `Actions` namespaces, so
keep webhook-only actions outside those namespaces. An MCP caller never
inherits an endpoint's identity.

### Removing it

Exclude `:goodbase_webhooks` in `app/user_apps.exs`
(`[exclude: [:goodbase_webhooks]]`) to disable webhooks without editing
upstream files. Upstream `config/config.exs`, `config/dev.exs`, and
`config/test.exs` already guard their webhook blocks with
`if app_enabled?.(:goodbase_webhooks)`.

If you delete `apps/goodbase_webhooks` permanently, remove your webhook lines
from `config/user_app.exs` and your routers, delete
`clients/cli/src/commands/webhooks.rs`, its `help/webhook-*.txt`,
`help/inbound-webhook-*.txt`, and `help/account-inbound-webhook-*.txt` files,
and its references in `clients/cli/src/commands.rs`, then run
`mix deps.unlock --unused`. The other apps do not call it directly. Without the
app, `config/config.exs` no longer registers the `"webhooks.signing_secrets"`
vault namespace, so no key is required for it. An existing database keeps the
webhook tables and their `vault_key_checks` rows without affecting the rest of
the app.

### Additional inbound handlers and secret rotation

Optional upstream apps register inbound handlers under
`config :goodbase_webhooks, :extra_inbound_handlers`, a keyword list merged
before `handlers:` where `key: false` suppresses an entry.

After a leaked `webhooks:manage` key, rotate the endpoint secrets too, because
revoking the key does not change secrets it could already reveal.

## Plugin receivers

Admit the package through the
[host adapter](../extensibility/plugins.md#activation-authority). Declare the
receiver once in `extensions/0`. Adding it to `handlers:` as well causes a
duplicate-key error, while explicit host handlers remain independent. See the
[synthetic fixture](../../app/apps/goodbase/test/fixtures/plugins/acme_events/fixture.exs)
for signed built-in and custom examples.

Handler scope bounds data ownership. Only installation admissions can expose
an installation receiver, which a superadmin manages. A dual-scope handler on
an account or managed admission appears only for eligible accounts. Always
derive the target from the endpoint, and never trust an account ID in the
request body. Account users still need normal inbound webhook permissions even
when the host manages activation. Plugin managers see disable impact only when
they also have webhook visibility.

Use endpoint creation, reveal, and rotation for encrypted signing secrets.
Verify exact raw bytes against the active secrets, including the previous
secret during the overlap window. Declare custom credentials in
`sensitive_headers:` for case-insensitive removal before storage. Return
`{:error, :invalid_payload}` from metadata extraction for invalid envelopes.
Keep verification, metadata extraction, and challenges free of writes and
external calls.

Contributed receivers run trusted local code inside the worker transaction.
Review them for external effects and unsafe logging before admission.
Contributed Jido actions are not supported. Use a durable unique receipt keyed
by account and external event ID, or a separate installation namespace for
global events, and commit the receipt with the local effect. Inbox
deduplication covers one endpoint during retention, so another endpoint, manual
replay, or later redelivery after retention can repeat the same business event.
Return `:ignore` for unsupported event types.

Turning off an endpoint stops intake, and disabling the plugin also retires
queued work and replay. Inspect retained endpoints and attempts, and monitor
`[:goodbase_webhooks, :inbound, :rejected]` and
`[:goodbase_webhooks, :inbound, :attempt, :stop]`. Restore compatible
activation to resume intake on enabled endpoints. Recreate or explicitly
migrate an endpoint after ownership or contract changes, because a reused key
cannot claim it.
