# OAuth change subscriptions

The optional [realtime app](../app/apps/goodbase_realtime/README.md) tells a browser when to read a resource again. Only a person signed in with OAuth can subscribe. The session needs `api:read`, and the person needs the resource's permission in that account. This applies to every resource you list and has no per-resource switch.

Service accounts and admin API keys cannot open the API socket. Software that needs current data should read the HTTP route on a timer.

## Set up a resource

Register the changes channel with your other product channels and list the resource. The [realtime README](../app/apps/goodbase_realtime/README.md#product-setup) has the full setup, including database sources.

```elixir
config :goodbase_web, :api_channels, %{
  "changes" => GoodBase.Realtime.ChangesChannel
}

config :goodbase_realtime, resources: [
  widgets: [
    audience: :account,
    permission: "widgets:read",
    authorize: &MyApp.Widgets.can_read_all?/1
  ]
]
```

Leave out `authorize` when the permission is enough. The callback receives a fresh account scope and must return true to allow delivery. False denies access, and an exception closes the channel so the client retries. Use the same policy as the HTTP read. A `realtime.resource.authorize` [hook](../app/apps/goodbase_realtime/README.md#additional-resource-checks) can narrow access across resources.

Do not list a resource when even the timing of a change should stay hidden from some of its readers. Never broadcast on the public changes topics yourself.

In React, call `useRealtimeInvalidation` with the account, the resource and the query keys to refresh. It runs when the session has `api:read` and the product's realtime transport is on, and stays idle otherwise. Outside React, use `subscribeInvalidations` from `@goodbase/api-client`.

## What is checked

The client sends only the protocol version and the account ID. Its identity comes from the signed handshake. The channel calls `GoodBaseWeb.ApiSocket.authorize_account/3` when it joins, before each delivery, when the account's permissions change, and every 60 to 70 seconds. Each check covers:

- the route and resource are still configured
- the account ID and slug still match
- the [OAuth grant](oauth-grant-lifecycle.md) is live, at the same generation, with `api:read`
- the person is still an active member with the permission
- the `authorize` callback and any hook allow it

A refresh that keeps the same scopes keeps the subscription, so a socket can outlive one access token. A refresh that drops a scope starts a new generation, and the client must open a new socket even if it still has `api:read`. A second sign-in by the same person cannot keep a revoked grant alive.

If the disconnect message is lost, the next check still stops delivery. A revocation that lands after the last check can race a message already being sent. Messages carry no data, so always authorize the HTTP read on its own.

Limits count per person and node, across all their sign-ins: 20 topics at once and 60 join attempts a minute by default.

## What the client does when access changes

- A 401 when the client asks for a socket token ends the session. A 403 or a refused join leaves HTTP access as it is.
- Losing access to a resource clears the queries of that resource. Show protected data only when the current permissions and the channel status allow it.
- Changing the session's scopes clears cached data and reconnects.
- After a rejoin the client reads again. Visible queries also refresh every 60 to 70 seconds, which repairs a missed message.
- Your product must clear any cache it saves to disk.

To stop a resource, remove it from the registry on each node. Existing subscriptions end at the next check, before any further delivery. HTTP reads are not affected.

## Verification

Run these from the repository root with a private Mix build and a disposable test database. The grant race tests commit their fixtures.

```sh
(cd app && mix test apps/goodbase_realtime/test apps/goodbase_web/test/goodbase_web/{grant_lifecycle_test.exs,grant_race_test.exs,channels/api_socket_test.exs,controllers/api/v1/api_oauth_test.exs})
bun test packages/api-client/src packages/react/src
```

The [combined exercise](../app/apps/goodbase_realtime/e2e/run.exs) runs separately. It needs Realtime and the [opt-in CDC app](../app/apps/goodbase_cdc/README.md), the test OAuth client, Bun workspace dependencies, Node with playwright-core resolvable, and Chromium. Use a disposable local PostgreSQL cluster with logical WAL, finite positive slot retention and TLS for localhost. Configure the test Repo port explicitly (Ecto can override PGPORT), with a pool of 40 for Sandbox auto mode. Use a migration login able to create publications and slots, and a dedicated non-superuser replication login named cdc_reader with execute on pg_control_system() and local test authentication. The test uses the fixture password `unused`. Use a private BEAM distribution environment. Set RT_TEST_DB to the actual isolated Repo database, RT_HTTP_PORT to an unused port, CDC_TEST_CA to the absolute CA path and CHROMIUM to the executable. The test commits users, grants and CDC history. Destroy the cluster after the run.

```sh
export MIX_ENV=test GOODBASE_APPS=all
export RT_BUNDLE="$(mktemp -d)/browser.js"
bun build packages/react/e2e/oauth.jsx --outfile="$RT_BUNDLE"
(cd app && mix ecto.create && mix ecto.migrate && elixir --sname "rt_test_$$" -S mix run apps/goodbase_realtime/e2e/run.exs)
```

One node runs WalEx, the real Phoenix endpoint and a test-only authenticated filtered count. A second BEAM node runs the database dispatcher and PubSub. Chromium joins two account views, checks one exact hint, loses its connection during another write and reconciles after rejoining. The test then disconnects the BEAM nodes and completes another dispatch. It waits a real polling interval for repair without a hint, withdraws one account's policy and checks that the other stays live without extra join attempts. This does not exercise multi-host networking, mixed-version upgrades or production fan-out.
