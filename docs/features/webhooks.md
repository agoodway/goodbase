# Webhooks

`apps/goodbase_webhooks` is optional. It delivers your app's events to each
account's HTTPS endpoints, signed per [Standard Webhooks](https://www.standardwebhooks.com),
with retries, a delivery log and redelivery. Accounts manage endpoints from a
settings page, the JSON API and MCP tools. You declare event types and call
`emit`; you write no delivery code.

### Turning it on

Nothing is exposed until you turn it on. Put these lines in
`config/user_app.exs`, with your own sources (`config/config.exs` has them
commented out):

    config :goodbase, GoodBase.Authorization, features: [GoodBase.Webhooks.Permissions]
    config :goodbase, GoodBase.Notifications, sources: [GoodBase.Webhooks.NotificationSource]
    config :goodbase_webhooks, GoodBase.Webhooks, sources: [MyApp.Webhooks.Orders]

plus the `dashboard_nav` item under them. A later `features:` or `sources:`
line replaces an earlier one, so add these modules to the lists you already
have. Webhooks stores signing secrets in the vault namespace
`"webhooks.signing_secrets"`. In production, set `GOODBASE_VAULT_KEY`
(`openssl rand -base64 32`); with webhooks on, a release without a key for
that namespace refuses to start. Dev and test use fixed keys from `dev.exs`
and `test.exs`. See [Encryption at rest (vault)](../core/platform-services.md#encryption-at-rest-vault).

Then mount the routes in your routers:

    # MyAppWeb.Router (use GoodBaseWeb.BrowserRouter)
    import GoodBaseWeb.Webhooks.Routes

    account_scope MyAppWeb do
      webhook_routes()
    end

    # MyAppWeb.ApiRouter (use GoodBaseWeb.ApiRouter), at the top level
    import GoodBaseWeb.Webhooks.Routes
    webhook_api_routes()

A product with no routers yet needs only those lines inside a module that uses
`GoodBaseWeb.BrowserRouter` or `GoodBaseWeb.ApiRouter`, named in
`config :goodbase_web, :browser_router` and `:api_router`. The settings page is
at `/dashboard/accounts/<slug>/webhooks`. Mounting API routes without the
feature in the catalog stops the app at boot with the missing permission's name.

| Permission | Default roles | Allows |
|------------|---------------|--------|
| `webhooks:view` | Admin | Seeing endpoints, event types and deliveries |
| `webhooks:manage` | Admin | Creating, changing and deleting endpoints, revealing and rotating secrets, test sends and redelivery |

Accounts created before you turned it on get the permissions from a data
migration in your app (see "Giving a new permission to existing roles"):

    def up do
      GoodBase.Authorization.grant_to_template_roles("admin", ["webhooks:view", "webhooks:manage"])
    end

### Declaring event types

A source module in your app names a group of event types. Each type has a
sample, which test sends deliver and the event type list shows:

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

Type names start with the source's key and a colon. The app checks the catalog
at boot and refuses to start on a duplicate name or a name outside its source.
An endpoint subscribes to exact names, or to a whole source as `"orders:*"`.
`GoodBase.Webhooks.Example` is on in dev and test, so a fresh clone can send
`example:ping` from the page.

### Emitting

Call `GoodBase.Webhooks.emit/4` inside the transaction of the change it reports,
so a rollback sends nothing:

    Repo.transaction(fn ->
      order = Repo.update!(Order.paid_changeset(order))
      {:ok, _} = GoodBase.Webhooks.emit(order.account_id, "orders:paid", %{"order_id" => order.id})
      order
    end)

`data` is a string-keyed map. A type outside the catalog raises, and a body
over 256 KB returns `{:error, :payload_too_large}`. With no subscribed endpoint,
`emit` writes nothing and returns `{:ok, nil}`.

### What a receiver gets

Each delivery is a `POST` with this JSON body, sent byte for byte the same on
every attempt:

    {"id": "<event id>", "type": "orders:paid", "occurred_at": "2026-12-10T09:00:00Z",
     "account": "<account slug>", "data": {"order_id": "ord_123"}}

and these headers: `webhook-id` (the event id), `webhook-timestamp` (Unix
seconds), `webhook-signature` and `content-type: application/json`. Receivers
should deduplicate on `webhook-id` and not rely on order.

The signature is `v1,` and the base64 HMAC-SHA256 of
`"<webhook-id>.<webhook-timestamp>.<body>"`, keyed by the base64 part of the
`whsec_` secret. During a rotation the header holds two signatures separated by
a space; accept either. In Elixir:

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

Also reject a timestamp more than a few minutes old. The
[Standard Webhooks libraries](https://github.com/standard-webhooks/standard-webhooks/tree/main/libraries)
do all of this in most languages.

### Retries and disabling

A 2xx succeeds. Anything else, a redirect or a timeout is retried after about
5 seconds, 5 minutes, 30 minutes, 2 hours, 5 hours, 10 hours and 10 hours,
then the delivery fails after its eighth attempt. A longer `Retry-After` wins,
up to 10 hours. Each endpoint retries on its own, so a failing endpoint never
delays another.

An endpoint that answers 410, or has failed every delivery for 5 days, is
turned off and members with `webhooks:manage` are notified. Turning it back on
sends its pending deliveries at once. Any delivery can be redelivered from the
log, the API or MCP. Events older than 30 days are deleted with their
deliveries (`retention_days:` in the `GoodBase.Webhooks` config).

Endpoint URLs must be public HTTPS. Private, loopback, link-local and metadata
addresses are refused when the URL is saved and again, after DNS, when each
request is sent. Dev and test allow `localhost` through `allow_hosts:`.

### API and MCP tools

Once mounted, `/api/v1` has twelve operations tagged Webhooks in the OpenAPI
document: event types, endpoints (list, get, create, update, delete, secret,
rotate, test) and deliveries (list, get, redeliver). Revealing a secret needs
`api:write`. Service accounts can use these operations with `webhooks:view` and
`webhooks:manage`, once you add those names to `external_permissions`. A key of a
service account with `webhooks:manage` can reveal and rotate signing secrets, so
if one leaks, revoke it and rotate the endpoints' secrets too. The CLI wraps them as `webhook-endpoints`,
`webhook-deliveries` and `webhook-event-types`.

For MCP, add `GoodBase.Webhooks.MCP.EndpointTools` and
`GoodBase.Webhooks.MCP.DeliveryTools`, or only the second for an agent that may
read and redeliver but not change endpoints, to your server's `components:`. With
no server of your own, point `config :goodbase, GoodBase.MCP, server:` at
`GoodBase.Webhooks.MCP.Server`. `create_webhook_endpoint` returns the new
secret once; no other tool returns a secret.

### Rotating keys

An endpoint's signing secret rotates from its page, the API or MCP. The old
secret keeps signing next to the new one for 24 hours, so receivers can switch
without missing events.

The key that encrypts secrets at rest is a vault key. Rotate it with the
vault's [rotation steps](../core/platform-services.md#rotating-a-key), using
`GoodBase.Release.vault_reencrypt("webhooks.signing_secrets")` or
`mix goodbase.vault.reencrypt --namespace webhooks.signing_secrets`. To try
it in dev, set the namespace's `ciphers:` in `config/user_app.dev.exs` with
the new key first and the key from `dev.exs` after it, then run the Mix task.

### Inbound webhooks

`apps/goodbase_webhooks` also receives webhooks from external services,
independently of outbound webhooks. Superadmins manage installation-wide
endpoints at `/admin/inbound-webhooks` and `/api/v1/admin/inbound-webhooks/*`;
each endpoint gets an opaque URL (`/webhooks/in/whin_<random>`) and an
encrypted signing secret (either generated or pasted from an external provider).

Turn it on in `config/user_app.exs`:

    config :goodbase_webhooks, GoodBase.Webhooks.Inbound,
      handlers: [MyApp.Webhooks.Resend]

    config :goodbase_web, :webhook_receiver_plug, GoodBaseWeb.Webhooks.Inbound.Plug

    config :goodbase_web, :admin_nav,
      system: [
        items: [
          inbound_webhooks: [label: "Inbound webhooks", path: "/admin/inbound-webhooks"]
        ]
      ]

and mount the route macros in your routers:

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

To enable account-scoped inbound receivers at
`/dashboard/accounts/<slug>/webhooks/inbound` and `/api/v1/inbound-webhooks/*`,
add `GoodBase.Webhooks.Inbound.Permissions` to
`config :goodbase, GoodBase.Authorization, features: [...]` (granting
`inbound_webhooks:view` and `inbound_webhooks:manage` to Owner and Admin by
default, never Member), opt handlers in with `scope: :account` or `scope: :both`
(omitted `scope:` defaults to `:installation`), and add the dashboard sidebar
item. Mount `account_inbound_webhook_routes()` before `webhook_routes()` when
both are present so `/webhooks/inbound` matches ahead of `/webhooks/:id`.
Account-capable handlers must scope their domain lookups and writes to
`event.account_id`, including on replay. The CLI exposes
`account-inbound-webhook-handlers`, `account-inbound-webhook-endpoints`, and
`account-inbound-webhook-events` alongside the existing superadmin commands.
`account-inbound-webhook-endpoints` also has `grants`, `bind` and
`revoke-grant` for action endpoints (see below).

Write one handler module per integration. Everything integration-specific lives
there:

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

`verifier:` defaults to `:standard_webhooks`. Built-in options are
`:standard_webhooks`, `{:hmac_sha256, header: "...", prefix: "...", encoding: :hex | :base64, timestamp_header: "..."}`,
`:bearer`, `{:header_secret, header: "..."}`, `:custom` (implement `verify/3`),
and `:configurable` (superadmin picks a built-in verifier per endpoint in the
UI or API). Optional callbacks `extract_metadata/2` and `handle_challenge/3`
let a handler extract custom event IDs/types or answer synchronous handshake
probes before queueing.

Accepted requests are stored in `inbound_webhook_events` with atomic
`(endpoint_id, external_id)` deduplication, sensitive headers stripped, and
processed asynchronously by `ProcessJob` with backoff retries and manual replay.
Rejected requests (bad signature, stale timestamp, disabled or unknown token,
oversized body, rate-limited) write nothing to Postgres and emit
`[:goodbase_webhooks, :inbound, :rejected]` telemetry to `/admin/debug-log`.
Rate limits use `:inbound_webhook_ip` (300/min) and `:inbound_webhook_endpoint`
(120/min) under `GoodBase.RateLimit` and can be overridden in config.

### Jido actions as inbound handlers

A Jido action can be an inbound handler without a second module. Add
`use GoodBase.Webhooks.Inbound.Action` after `use Jido.Action` and register the
module in `handlers:` like any other handler:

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

Webhooks does not depend on Jido. A product that registers an action adds
`{:jido_action, "~> 2.4"}` to its own app (Routines already brings it). Products
that only use `Inbound.Handler` modules need neither Jido nor Routines.

**Input.** By default the action receives the top-level JSON fields its schema
declares, under the schema's own key types; undeclared fields are dropped and
absent ones stay absent, so Jido applies defaults and required checks. The body
must be a JSON object. `schema: []` receives `%{}`. Catalog validation at
startup rejects actions without a description, and schemas Goodbase cannot map
safely: wildcard keys, top-level unions, opaque schemas, plain JSON Schema maps,
and keys declared both as atom and string. A transform does not make such a
schema acceptable.

When the provider's payload has another shape, add `transform/1` to the same
module. It receives the stored event and returns `{:ok, params}`, `:ignore` or
`{:error, reason}`:

    @impl GoodBase.Webhooks.Inbound.Action
    def transform(%{event_type: "contact.created", payload: %{"properties" => fields}})
        when is_map(fields) do
      {:ok, %{email: fields["email"], name: fields["fullName"]}}
    end

    def transform(%{event_type: "contact.created"}), do: {:error, :invalid_contact}
    def transform(_event), do: :ignore

The result may hold only declared keys, in their declared types; anything else
fails the event permanently. Keep transforms free of writes and external calls:
retries and replays run the current transform against the original payload.

**Identity.** The endpoint, never the payload, decides whose authority the
action uses:

- An account action runs as a service account in the endpoint's account, with
  `context.scope` for that identity limited to the action's `permissions:`.
  List only service-safe permissions: each must be in the permission catalog
  and in `config :goodbase, GoodBase.ServiceAccounts, safe_permissions: [...]`,
  and the account action must have at least one. `external_permissions` does not
  apply here. It covers only requests with an API key. Register the execution
  resolver so attempts can load that scope:

      config :goodbase, GoodBase.ServiceAccounts,
        resolvers: [inbound_webhooks: GoodBase.Webhooks.Inbound.ExecutionResolver]

- An installation action (`scope: :installation`, no `permissions:`) runs with
  `context.scope` set to `nil`. Configuring its endpoint grants the superadmin's
  privileges to nothing.

Both get `context.webhook` with `event_id`, `endpoint_id`, `external_id`,
`event_type` and `received_at`. Actions shared with other callers must work
without it.

**Grants.** Creating an account action endpoint requires `service_account_id`
and binds a grant: an immutable record of the service account, its generation
and the action's permissions. The member needs `inbound_webhooks:manage`,
`service_accounts:view`, `service_accounts:delegate` and every permission the
action declares, and the service account must hold them too. An endpoint can be
turned on only with an unrevoked current grant. Each accepted event keeps the
grant it arrived under, and every attempt, including replay, re-checks that
grant: changing the endpoint to another service account affects only new
deliveries, and earlier events never run as the new identity. Revoking a grant
needs a reason and cannot be undone; revoking the current one also turns the
endpoint off. Events under a revoked grant fail instead of retrying, and replay
refuses them. Revealing or rotating the endpoint secret and replaying an event
need the same delegation rights as binding. The endpoint page and the API
(`GET`/`POST /api/v1/inbound-webhooks/endpoints/:id/grants`,
`POST .../grants/:grant_id/revoke`) show and change grants.

**Retries and effects.** Webhooks owns retries: the action runs with Jido's
retries and timeout off, and Jido directives are refused. Invalid input,
authorization failures and stale grants fail permanently; other errors back off
and retry. Deduplication does not make effects exactly-once, because a worker
can stop after a write and before recording success. Make writes idempotent,
for example keyed on `context.webhook.event_id`.

**Keys and MCP.** The handler `key` names the integration on stored endpoints
and events. Give a new action a new key: repurposing a legacy handler's key
would run the action against that handler's retained events, which were
accepted without a grant and fail. Registering an inbound action does not
expose it over MCP. Routines discovers actions only under its configured
`Actions` namespaces, so keep webhook-only actions outside them, and an MCP
caller never inherits an endpoint's identity.

### Removing it

Delete `apps/goodbase_webhooks`, remove the config and router lines that name
it (in `config.exs`, `user_app.exs`, `dev.exs` and `test.exs`, and your
routers),
delete `clients/cli/src/commands/webhooks.rs`, its `help/webhook-*.txt`,
`help/inbound-webhook-*.txt`, and `help/account-inbound-webhook-*.txt` files
and its two lines in `commands.rs`, then run `mix deps.unlock --unused`. The
other apps do not name it. Without the app, `config.exs` no longer registers
the `"webhooks.signing_secrets"` vault namespace, so no key is needed for it.
An existing database keeps the webhook tables and their `vault_key_checks`
rows, which does no harm.

### Additional inbound handlers and secret rotation

Optional upstream apps register inbound handlers under `config :goodbase_webhooks, :extra_inbound_handlers`
(a keyword list merged before `handlers:`, where `key: false` suppresses an
entry).

After a leaked `webhooks:manage` key, rotate the endpoint secrets too: revoking
the key does not change secrets it could reveal.

## Plugin receivers

Admit the package through the [host adapter](../extensibility/plugins.md#activation-authority).
Declare the receiver once in `extensions/0`. Adding it to `handlers:` as well
causes a duplicate-key error. Explicit handlers remain independent. See the
[synthetic fixture](../../app/apps/goodbase/test/fixtures/plugins/acme_events/fixture.exs)
for signed built-in and custom examples.

Handler scope bounds data ownership. Only installation admissions can expose
an installation receiver, managed by a superadmin. A dual-scope handler on
an account or managed admission appears only for eligible accounts. Always
derive the target from the endpoint. Never trust an account ID in the body.
Account users need normal inbound webhook permissions even if the host manages
activation. Plugin managers see disable impact only with webhook visibility.

Use endpoint creation, reveal and rotation for encrypted signing secrets.
Verify exact raw bytes with the active secrets, including the previous secret
during overlap. Declare custom credentials in `sensitive_headers:` for
case-insensitive removal before storage. Return `{:error, :invalid_payload}`
from metadata extraction for invalid envelopes. Keep verification, metadata
and challenges free of writes and external calls.

Contributions run trusted local code in the worker transaction. Review for
external effects and unsafe logging before admission. Contributed Jido actions
are unsupported. Use a durable unique receipt keyed by account and external
event ID, or a separate installation namespace for global events. Commit the
receipt with the local effect. Inbox deduplication covers one endpoint during
retention. Another endpoint, manual replay or later redelivery after retention
can repeat the same business event. Return `:ignore` for unsupported types.

Turning off an endpoint stops intake. Disabling the plugin also retires queued
work and replay. Inspect retained endpoints and attempts, and monitor
`[:goodbase_webhooks, :inbound, :rejected]` and
`[:goodbase_webhooks, :inbound, :attempt, :stop]`. Restore compatible activation
to resume intake on enabled endpoints. Recreate or explicitly migrate an
endpoint after ownership or contract changes. A reused key cannot claim it.
