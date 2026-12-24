# Account resource invalidations

Realtime is optional and starts with an empty registry. Every listed resource accepts members who signed in with OAuth, hold `api:read` and have the resource's `permission`. OAuth is the only credential and needs no setting per resource. Service accounts and admin API keys cannot open a socket, so they cannot subscribe. They should read the HTTP snapshot on a timer. See [OAuth grant lifecycle](../auth/oauth-grant-lifecycle.md) for how API OAuth grants and generations are verified.

The same membership and product policy must authorize the HTTP read. Use only resources whose change timing is visible to every authorized reader in that account.

## Product setup

Include `goodbase_realtime` alongside core and web. In the product config add the changes entry to the existing channel map, keeping other entries. Declare the permission in the product catalog first.

```elixir
config :goodbase_web, :api_channels, %{
  "changes" => GoodBase.Realtime.ChangesChannel,
  "chat" => MyAppWeb.ChatChannel
}

config :goodbase_realtime, resources: [
  widgets: [
    permission: "widgets:read",
    audience: :account,
    sources: [
      [stream: "primary", table: "public.widgets", operations: [:insert, :update, :delete]]
    ]
  ]
]
```

Omit `sources` for product-only invalidation. Call `GoodBase.Realtime.invalidate(account.id, "widgets")` after commit. Success means PubSub accepted the hint, including when nobody is connected.

### Additional resource checks

Register a host [hook provider](../extensibility/hooks.md) for `realtime.resource.authorize`
to narrow access across resources. The version 1 account check runs on join and
every reauthorization, after the standard permission and any existing
`authorize: &MyApp.Widgets.can_read_all?/1` policy succeed. To migrate a policy,
move it into the matching hook clause and remove its resource callback.

```elixir
defmodule MyApp.ResourceAccess do
  @behaviour GoodBase.Hooks.Provider
  @behaviour GoodBase.Hooks.Callback

  @impl true
  def handlers do
    [%GoodBase.Hooks.Handler{
      id: "widgets.read_all", key: "realtime.resource.authorize",
      version: 1, kind: :check, callback: __MODULE__
    }]
  end

  @impl true
  def call(%{context: %{scope: scope}}, %{"resource" => "widgets", "permission" => "widgets:read"}) do
    if MyApp.Widgets.can_read_all?(scope), do: :ok, else: {:error, :forbidden}
  end

  def call(_, _), do: :ok
end

config :goodbase, :extra_hook_providers, widgets: MyApp.ResourceAccess
```

The hook receives the freshly authorized account scope. A veto hides the resource
on join and revokes existing access. Exceptions and `{:error, :unavailable}`
close the channel for retry. Neither failure delivers an invalidation.

For database changes include the opt-in `goodbase_cdc` app and follow [its setup](cdc/README.md). Add this entry alongside existing destinations only when both apps are installed.

```elixir
config :goodbase_cdc, :extra_destinations, widgets_live: GoodBase.Realtime.CDCDestination
```

Add `widgets_live: [resource: :widgets, fields: []]` to the routes of each selected operation. Keep the same destination ID for every source of a resource. The registry is an allowlist. Only the CDC manifest selects changes. A missing adapter, mismatched source, ordered hint or nonempty projection fails manifest validation. The optional destination callback `transfer_invalidation?/0` opts into two independent empty projections on a FULL identity ownership transfer. Ordinary routes are skipped. No new migrations or replication connections are required.

Drain before changing routes. Removing a destination leaves pending work out of dispatch. If its original stream, operation, table or public settings no longer match, dispatch holds the hint and checks again after a minute. Remove the resource to deny joins and revoke on the next check. Keep HTTP reconciliation available. After a capture gap, refresh current HTTP snapshots. Publication can repeat after a crash and browsers can miss hints.

## Wire and client contract

Join `app:changes:<slug>:<resource>` through ApiSocket with exactly `{v: 1, account_id: expectedId}`. Join success, `invalidate` and `access_revoked` carry only `{v: 1}`. Client pushes are rejected. The channel rechecks the exact OAuth grant generation, signed scopes, user, account, slug, membership and permissions before delivery, on permission notifications and every 60–70 seconds. A failed lookup closes for retry. Access loss sends a best-effort revocation then closes. A commit can still race the last check. Never use a hint to authorize a read.

Per node and user, across all their OAuth grants, the defaults are 20 concurrent topics and 60 join attempts in a minute starting with the first attempt. Throttling advises a 60-second retry. Configure `max_topics`, `max_joins`, `batch_ms` (100), `check_ms` (60000 plus jitter) and `high_water` (100 queued messages) under `:goodbase_realtime`. Mailbox pressure closes a channel for catch-up. Telemetry under `[:goodbase, :realtime]` reports join outcome, authorization duration in native units and overload queue length.

```ts
const target = {accountId: account.id, accountSlug: account.slug, resource: "widgets"}
const root = ["account", sessionKey, account.id, "widgets"] as const
const live = useRealtimeInvalidation({...target, queryKeys: [root], enabled: canRead})
const readable = canRead && live.status !== "denied"
```

Import the hook from `@agoodway/goodbase-react`. The hook runs when the session has `api:read` and stays idle otherwise, for example with a service account key. Enable the product's realtime transport and mount inside AuthProvider, RealtimeProvider and QueryClientProvider. Use a non-secret session identifier. Use JSON-safe prefixes for all related views. Gate protected rendering and query enablement on `readable`, honor AbortSignal and never display previous-account placeholders. The hook cancels matching reads on last cleanup, batches refreshes for 100 ms, marks inactive queries stale and follows overlapping reads with a trailing refresh. It reconciles on focus, online and every 60–70 seconds while visible. Disabled hooks stay idle. Provide independent HTTP polling when realtime is off. HTTP errors should expose numeric `status`. A 401/403 purges matching queries and a 404 removes the exact entry. Products own persisted-cache removal. Call `live.retry()` after verifying restored access.

Outside React, use `subscribeInvalidations(socket, target, {onStatus, onInvalidate, onDenied})` from `@agoodway/goodbase-api-client`. Each successful join and valid hint calls `onInvalidate`. A malformed v1 frame requests reconciliation. Denial and incompatible versions stop automatic retries. Call the returned cleanup on teardown. Disconnect the old socket before principal replacement and create fresh subscriptions for the next session. The React AuthProvider already remounts children on identity change.

A refresh that keeps the same scopes preserves the subscription, so a socket can outlive one access token. A refresh that drops a scope starts a new generation, and the client must open a new socket even if it still has `api:read`. A second sign-in by the same person cannot keep a revoked grant alive. A 401 when requesting a socket token ends the session; a 403 or refused join leaves HTTP access as it is.

## Verification

Run the unit and grant-race tests from the repository root with a private Mix build and a disposable test database. The grant race tests commit their fixtures.

```sh
(cd app && mix test apps/goodbase_realtime/test apps/goodbase_web/test/goodbase_web/{grant_lifecycle_test.exs,grant_race_test.exs,channels/api_socket_test.exs,controllers/api/v1/api_oauth_test.exs})
bun test packages/api-client/src packages/react/src
```

The [combined exercise](../../app/apps/goodbase_realtime/e2e/run.exs) runs separately. It needs Realtime and the [opt-in CDC app](cdc/README.md), the test OAuth client, Bun workspace dependencies, Node with `playwright-core` resolvable, and Chromium. Use a disposable local PostgreSQL cluster with logical WAL, finite positive slot retention and TLS for localhost. Configure the test Repo port explicitly (Ecto can override `PGPORT`), with a pool of 40 for Sandbox auto mode. Use a migration login able to create publications and slots, and a dedicated non-superuser replication login named `cdc_reader` with execute on `pg_control_system()` and local test authentication (fixture password `unused`). Use a private BEAM distribution environment and set `RT_TEST_DB` to the isolated Repo database, `RT_HTTP_PORT` to an unused port, `CDC_TEST_CA` to the absolute CA path and `CHROMIUM` to the executable. The test commits users, grants and CDC history; destroy the cluster after the run.

```sh
export MIX_ENV=test GOODBASE_APPS=all
export RT_BUNDLE="$(mktemp -d)/browser.js"
bun build packages/react/e2e/oauth.jsx --outfile="$RT_BUNDLE"
(cd app && mix ecto.create && mix ecto.migrate && elixir --sname "rt_test_$$" -S mix run apps/goodbase_realtime/e2e/run.exs)
```

One node runs WalEx, the Phoenix endpoint and a test-only authenticated filtered count; a second BEAM node runs the database dispatcher and PubSub. Chromium exercises live hints, reconnect reconciliation, node-disconnect polling repair and policy withdrawal. This does not exercise multi-host networking, mixed-version upgrades or production fan-out.
