# CDC phase 3 — Realtime subscriptions and React hooks

**Proposed design.** A product opts an account-wide resource into realtime. When a committed change may affect that resource, authorized subscribers receive a hint to read it again. The existing HTTP read owns filtering, pagination, serialization and authorization. A browser can recover the current result without reconstructing the sequence of writes.

For example, moving a widget out of a filtered list can change two pages, a detail view and a count. One `widgets` hint invalidates all four under an account-specific query prefix. No browser needs the old or new row. This trades extra reads for a small protocol and correct handling of deletes and derived views. Audit feeds, per-row subscriptions, client predicates, optimistic reconciliation and guaranteed delivery to devices are outside this phase.

## Ownership and delivery boundary

- Phase 1 owns optional `goodbase_cdc`, WalEx, source selection, normalization, durable destination handoff, retry infrastructure and webhooks. Use the [phase 1 change contract](phase-1.md#destination-fields). Realtime needs only routing metadata. Exclude handoff tables from capture.
- Ship a default-off `goodbase_realtime` umbrella app depending on core and web. It owns the resource registry, Phoenix channel, authorization and private PubSub delivery. Neither core app references it. Keep the internal publisher independent of CDC so product code can invalidate registered resources without replication. Phase 3 ships database subscriptions only. Presence, streaming and general broadcast APIs are outside scope.
- Register a map-based destination from realtime through phase 1 configuration only when both apps are enabled. Neither optional app imports the other. Validate resources, operations and destination callbacks before starting capture. Use a stable destination ID per resource. No extra replication connection, workflow or webhook is required.
- [WalEx](https://github.com/agoodway/walex) defaults to acknowledging receipt before handlers necessarily finish. Its [delivery guide](https://github.com/agoodway/walex/blob/v4.10.0/docs/guides/delivery-guarantees.md) describes synchronous dispatch with `durable_slot: true` and `ack_after_processing: true` on PostgreSQL 13+. Use the [phase 1 WalEx pin and slot policy](phase-1.md#walex-dependency-decision). Phase 1 must commit durable work for every selected destination before reporting handler success. A spawned task or PubSub send alone cannot satisfy this requirement. A failed handoff can delay WAL acknowledgement. A slow browser or failing broadcast after handoff cannot.
- Use the phase 1 identity `(stream, lsn, change_index)` plus destination, account ID and resource for each durable delivery, assuming stable identities on replay. A transaction can contain multiple changes. Never deduplicate on LSN alone. Resolve matching routes at handoff and recheck that they remain enabled at dispatch. Require an explicit `fields: []` on each realtime route. Persist only routing metadata for the hint. A crash after publication can repeat it. Success means PubSub accepted publication, even with zero listeners. There is no browser acknowledgement, replay endpoint or globally ordered sequence.

## Opt-in configuration

Illustrative product configuration in `app/config/user_app.exs`. Only `:api_channels` is an existing registration contract. The CDC keys, modules and product permission below are proposals. Enable both optional apps for database subscriptions. Merge the destination into the phase 1 configuration and add `routes: [widgets_live: [resource: :widgets, fields: []]]` to each selected operation.

```elixir
config :goodbase_cdc, GoodBase.CDC,
  destinations: [widgets_live: GoodBase.Realtime.CDCDestination]

config :goodbase_realtime,
  resources: [
    widgets: [
      stream: "primary",
      table: "public.widgets",
      operations: [:insert, :update, :delete],
      permission: "widgets:read",
      audience: :account
    ]
  ]

config :goodbase_web, :api_channels, %{
  "changes" => GoodBase.Realtime.ChangesChannel,
  "chat" => MyAppWeb.ChatChannel
}
```

Add entries alongside existing destinations and channel names. Preserve the whole channel map when editing configuration. The product declares `widgets:read` in the authorization catalog and uses the same read policy for HTTP. Removing the integration means removing its route, destination, adapter dependency and hook calls together. With no registration, existing sockets and notifications continue working. No new REST route, generated SDK operation or CLI command is required.

Validate enabled routes at startup. Reject duplicate public names, invalid topic segments, unknown permissions, unsupported operations, unconfigured sources and missing account routing. Allow several resources per table and several source rules under one resource with a single audience policy. Match exact configured stream, schema-qualified table and operation. Never turn client strings into atoms or expose database names as a discovery API.

**Eligibility is stricter than list access.** The fact that some row changed, including timing and frequency, must itself be visible to every authorized subscriber. Exclude owner-only rows, private notes and mixed-visibility tables even if the HTTP endpoint filters correctly. Require explicit account-wide eligibility. Default to `ownership: :immutable`. For deletes require a trusted old account ID from the source, with appropriate replica identity. Opt in per table with `ownership: :transferable`. Phase 1 creates independent invalidations for the old and new accounts in one transaction. Authorize each separately. Missing required scope stops capture and alerts the operator. Never guess the tenant or broadcast globally.

## Channel protocol and authorization

Follow [ApiSocket](https://github.com/agoodway/goodbase/blob/main/app/apps/goodbase_web/lib/goodbase_web/channels/api_socket.ex), [AppChannel](https://github.com/agoodway/goodbase/blob/main/app/apps/goodbase_web/lib/goodbase_web/channels/app_channel.ex) and the account checks in [NotificationsChannel](https://github.com/agoodway/goodbase/blob/main/app/apps/goodbase_web/lib/goodbase_web/channels/notifications_channel.ex). Exchange the existing bearer credential at `POST /api/v1/socket_token` for the 60-second handshake token used at `/api/v1/socket`. Its TTL governs connection establishment. An open socket still needs ongoing authorization.

| Direction | Contract |
| --- | --- |
| Join | `app:changes:<account_slug>:<resource>` with `{"v":1,"account_id":"<expected-id>"}`. Require exact shape and a matching resolved ID to prevent slug reuse. |
| Reply | `{"v":1}` after subscription and authorization. No snapshot or watermark. |
| Server event | `invalidate` with `{"v":1}`. The topic determines the resource. |
| Access lost | Best-effort `access_revoked` with `{"v":1}`, then normal channel stop. |
| Failure | Generic `not_found` for hidden, unknown or denied topics, `insufficient_scope` for missing read scope, `unsupported_version` for incompatible clients, `unavailable` for transient policy failures. |

Reject client pushes, wildcard topics, filters and extra join parameters. Limit concurrent topics and join rate per principal. Never send rows, IDs of changed records, operations, actor information, timestamps, WAL positions or query keys. Do not emit Phoenix broadcasts on public channel topics. The destination publishes a private tuple on a distinct internal PubSub topic keyed by canonical account ID and resource. AppChannel delegates `handle_info/2` to the adapter, which alone can push a validated hint to that socket. This avoids bypassing per-subscriber policy through direct broadcast.

1. Validate version, resource and slug. Require explicit `api:read`, resolve an active account and compare the expected ID. Use only authenticated assigns for identity. Subscribe to `Authorization.subscribe(account.id)` and the internal hint topic before the final check so concurrent changes queue during join. Clean up failed joins.
2. Reload active account, user, membership and credential validity. Require both the original socket read scope and live proof of that same OAuth authorization as described below. API keys cannot open the socket. Never widen socket scopes after a grant change. Require reconnect on scope replacement and invalidate old credentials. Use [Authorization.load_scope/2 and authorize/2](https://github.com/agoodway/goodbase/blob/main/app/apps/goodbase/lib/goodbase/authorization.ex) for the configured permission and enforce any additional product read policy. A cached `can?` result is insufficient.
3. Match queued messages to assigned ID and resource. Coalesce bursts per channel for a fixed 100 ms from the first hint, then repeat the live check immediately before push. On matching `{:permissions_changed, account_id}` recheck immediately, bypassing batching. If still allowed, refresh scope and invalidate even without a row change. Otherwise discard pending hints, revoke and stop. A lookup failure suppresses delivery and closes for retry. Preserve ApiSocket's existing grant disconnects.
4. Recheck quiet subscriptions on a jittered 60-second timer to catch lost permission messages. Stop on account deactivation, slug mismatch or disabled route. Process exit removes subscriptions. Revocation cannot recall data already delivered or exclude a commit between the last check and send. Minimize that window and independently authorize every HTTP read. Per-channel checks cost database work proportional to connected readers. Measure before introducing shared policy caches.

### OAuth grant requirement

[ApiSocket](https://github.com/agoodway/goodbase/blob/main/app/apps/goodbase_web/lib/goodbase_web/channels/api_socket.ex) binds one OAuth grant and its generation to the socket. Checking only for some live token of the same user and client would not be enough, because another token could keep that check true after read access is withdrawn. See the [grant lifecycle](https://github.com/agoodway/goodbase/blob/main/docs/oauth-grant-lifecycle.md).

Verify that generation and current `api:read` at join, before every push and during periodic checks. On scope reduction revoke the old generation, invalidate outstanding handshakes and disconnect affected sockets. Reauthorization requires a fresh handshake. Reject unavailable proof and never reuse another grant. Test an old signed handshake and a queued hint after reduction while another token remains active, including a lost disconnect notification.

## SDK and query contract

Extend [@goodbase/api-client](https://github.com/agoodway/goodbase/blob/main/packages/api-client/src/socket.ts) with a framework-independent helper. Keep Phoenix details out of product components. The proposed examples assume an authenticated socket and an account from the current session.

```ts
const target = { accountId: account.id, accountSlug: account.slug, resource: "widgets" }
const stop = subscribeInvalidations(socket, target, {
  onInvalidate: () => refreshWidgets(),
  onStatus: status => showConnectionState(status),
  onDenied: () => clearWidgets(),
})
// On teardown
stop()
```

Validate segments and frames at runtime. Report `idle | joining | live | recovering | denied | incompatible`. Invoke `onInvalidate` on every successful join and valid hint. Ignore unknown messages and report malformed v1 frames as a degraded subscription requiring reconciliation. Return an idempotent unsubscribe. Share one channel per socket, authenticated session generation and topic with a matching expected ID. Reject conflicting IDs. Attach listeners before join, reconcile late subscribers immediately when live, remove individual listeners on cleanup and leave on last unsubscribe. Bound pending work to a dirty flag per target. Discard callbacks from obsolete generations.

The starter [already mounts RealtimeProvider](https://github.com/agoodway/goodbase-web). Products enable the transport with `features.realtime` in `clients/web/src/user_app.ts` and opt into individual resources under `clients/web/src/app/`. Leave generic [useChannel](https://github.com/agoodway/goodbase/blob/main/packages/react/src/use_channel.ts) and [useChannelInvalidation](https://github.com/agoodway/goodbase/blob/main/packages/react/src/use_channel_invalidation.ts) available. The latter maps event names to static keys but does not own shared subscriptions, catch-up or denial cleanup. Add a specialized export to `@goodbase/react` using the SDK helper, `useSocket`, `useRealtimeEnabled` and `useQueryClient`.

```ts
// sessionKey is a non-secret principal/session generation, never a bearer token.
const root = ["account", sessionKey, account.id, "widgets"] as const
const live = useRealtimeInvalidation({
  ...target,
  queryKeys: [root],
  enabled: canReadWidgets,
})
const list = useQuery({
  queryKey: [...root, "list", filters],
  queryFn: ({ signal }) => fetchWidgets(account.id, filters, signal),
  enabled: canReadWidgets && live.status !== "denied",
  refetchInterval: 60_000,
})
```

Return `{status, error, retry}`. Retry after a verified permission or session change. Disabled hooks stay idle and HTTP remains independently usable. Use stable value comparisons so inline arrays and rerenders do not rejoin. Require nonempty, session- and account-specific prefixes covering detail, lists, counts and dependent views. Product code owns the mapping. Never accept cache selectors from the network.

- Deduplicate prefixes per QueryClient and batch hints for 100 ms. Call `invalidateQueries({queryKey, refetchType: "active"})` with prefix matching. Inactive results become stale for next use. Active enabled queries refetch despite the [default 30-second stale time](https://github.com/agoodway/goodbase/blob/main/packages/react/src/query_client.ts). Exclude static queries. Disabled queries need an explicit refresh on enable.
- If a matching request predates a hint or join, schedule one trailing refresh after it settles, including initial fetches. Track dirtiness during each refresh, avoid repeated cancellation under sustained traffic and observe query completion even for requests started outside the hook. Read from a consistent source or allow periodic reconciliation to cover replica lag.
- On denial, gate rendering and further reads immediately, cancel matching requests, then remove affected cached results including inactive entries. Honor AbortSignal and guard late responses by generation. Purge persisted copies if used. Apply the same rule to HTTP permission failures and remove deleted details on 404. On logout or principal replacement disconnect the old socket, rotate session identity and clear its caches even if authentication stays truthy. On account switch leave old topics and cancel old reads before binding new keys. Never show previous-account placeholder data.

## Recovery and operations

| Failure | Response |
| --- | --- |
| Write between initial GET and join, reconnect, or channel restart | Subscribe first, then invalidate on every join success. Socket open alone is insufficient. Use Phoenix rejoin for transient channel errors and the existing GoodBaseSocket fresh-token backoff for transport errors. Recreate a normally closed channel with bounded jittered backoff only if still subscribed and no terminal denial was received. |
| Denial or incompatible version | Leave to stop automatic rejoins. Keep topic denial separate from socket-wide `unauthorized` recovery. On terminal `auth_error` clear protected session state. Re-evaluate denied targets after account permissions refresh or explicit retry. |
| Lost final hint, network partition, sleeping tab or slot loss | Reconcile on focus and online transitions and poll active visible queries every 60 seconds with jitter in production, including while live. No sequence gap is detectable. After slot recovery follow phase 1 operations and force a refresh of affected resources. |
| Duplicate, delayed or reordered publication | Invalidate current state again. Never apply deltas. Retry reported publication failures through phase 1 with bounded retries and alert on exhaustion. A successful send cannot detect isolated nodes. |
| Slow clients, high fan-out or HTTP outage | Cap queues and disconnect overloaded channels for catch-up. Stagger recovery reads. Surface stale/error state and retry transient reads under query policy. Do not treat a failed read as an empty collection. |

A visible connected client with working HTTP should start a repair read within one polling interval plus jitter after a silent loss. Offline, paused and failing reads have no freshness bound. Permission notifications and polling reduce stale display time but cannot erase an offline user's previous knowledge.

Measure handoff age, publication errors, joins by outcome, authorization latency, dropped/coalesced hints, mailbox pressure, rejoins and HTTP refresh failures. Use bounded resource labels only. Exclude credentials, rows, account IDs and raw topics. Roll out one low-volume resource behind configuration, compare HTTP and authorization load to baseline, then expand. Disable the destination and close its channels to roll back, keeping HTTP polling and unrelated destinations running. For planned removal, stop new admission and drain before disabling. On immediate disable, suppress publication and hold pending work for audited retirement under phase 1. Keep the original stream generation across reconnects. After a discontinuity use a new generation and force HTTP reconciliation. Never reinterpret old pending hints under a replacement route.

## Verification and acceptance

1. **Capture integration.** Commit inserts, updates and deletes in a real publication, roll back another transaction, and crash after handoff and after publish. Verify no rollback hint, distinct same-LSN changes, safe repeats, scoped deletes and no acknowledgement dependency on a connected browser. Replay a transfer and verify one durable hint per account and resource, no row or peer identity in either frame, no webhook or agent work and no hint to a third account. Missing ownership must produce no partial handoff.
2. **Channel tests.** Use Phoenix channel tests through AppChannel with OAuth grants. Check that service account and admin keys cannot get a socket token. Deny malformed topics, write-only credentials, wrong accounts, reused slugs, inactive accounts, missing permissions and unregistered resources. Assert exact frame shape. Revoke while a hint is queued, drop the permission notification and simulate policy failure. No hint may pass a failed recheck. Verify retained permissions trigger refresh and unrelated subscriptions survive.
3. **SDK and React tests.** Use fake sockets, timers and a real QueryClient. Cover Strict Mode remounts, two listeners, last leave, disabled mode, generation changes, terminal errors and late callbacks. Assert one batch for a burst, one trailing read for an overlapping fetch, inactive keys stale, unrelated keys untouched and no protected data after denial.
4. **End to end.** With two accounts and two nodes, mutate through SQL while observing filtered views. Disconnect during writes, rejoin without another write, then silently suppress one final publication. Require correct HTTP results after join recovery and within the polling budget for silent loss. Confirm zero cross-account hints and no reconnect loop on denial.
5. **Independence.** Run `just check` and `just web check` for implementation. Test neither app, each app alone, and both together without webhooks, PgFlow/Jido or PgRest. Verify product invalidation without CDC and reject a configured database route missing its adapter. Existing notifications and product channels must still work.

## Configurable realtime defaults

Start with 20 concurrent resource subscriptions and 60 join attempts per minute per authenticated principal across sockets on each node. Return a retryable throttling error with backoff guidance. Coalesce to one pending hint per channel for 100 ms. Disconnect an overloaded channel at a mailbox high-water mark of 100 queued messages and recover by rejoining and refetching. This threshold cannot hard-bound an Erlang mailbox. Never delay permission checks behind the batching timer.

Use 100 ms client batching and independent 60-second intervals with up to 10 seconds of jitter for permission checks and visible-query reconciliation. Target a repair read within 70 seconds of silent loss under healthy conditions. Before rollout test expected fan-out, slow consumers and reconnect bursts across nodes. Measure authorization queries, mailbox growth, throttling, HTTP load and repair latency. Tune these starting values to the product's freshness and capacity targets.
