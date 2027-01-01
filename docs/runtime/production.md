# GoodBase Runtime in production

Production Runtime is off by default. When enabled, it exposes six audited
reads of recent LiveView activity and retained incidents. The
[development workflow](README.md) uses a separate local Unix socket. Production
never enables that socket or interactive tracing. An unpublished Runtime
returns an opaque 404.

## Prepare the release

1. Select `goodbase_runtime` alongside `goodbase` and `goodbase_web`. Run
   `GoodBase.Release.migrate()` with the migration role before activation.
2. Configure HTTPS and verify the connection scheme at the application. Trust
   scheme headers only when a trusted ingress strips client overrides. Keep
   tokens, authorization headers, and cursor keys out of logs.
3. Separate the database logins. Test permissions with the deployed roles
   before enabling collection. A database owner bypasses ordinary grant checks.
4. Decide who is a superadmin. Only superadmins can read examples, nodes and
   incidents. Membership and roles in the recorded account make no difference,
   and its owner has no access. See [Give access](#give-access).

The running application needs its usual account access, schema usage, access to
Runtime's approval, node, quota, incident, and link tables, and permission to
append to the ledger. To verify a reader, it also reads the sign-in and account
tables.
The following grants show the policy boundary. Replace the role names and check
inherited grants, table ownership, and existing defaults.

```sql
GRANT SELECT ON users, accounts, account_users, oauth_clients, oauth_tokens,
  oauth_api_grants, roles, role_permissions, account_user_roles,
  account_permissions, account_profiles, account_profile_config,
  account_profile_assignments, account_profile_overrides TO runtime_app;
GRANT SELECT, INSERT, UPDATE ON usage_windows, usage_receipts TO runtime_app;
GRANT SELECT, UPDATE (lock_anchor) ON runtime_policy_pins TO runtime_app;
GRANT SELECT, INSERT, UPDATE (generation, digest, enabled, retention_seconds, retention_uncertain_before)
  ON runtime_policy_pins TO runtime_operator;
GRANT INSERT ON runtime_ingress_denials TO runtime_app;
GRANT INSERT ON runtime_access_events TO runtime_app, runtime_operator;
GRANT SELECT (at, operation, deployment, account_id, gap_codes, count)
  ON runtime_access_events TO runtime_app;
GRANT SELECT, INSERT, UPDATE, DELETE ON runtime_approvals, runtime_nodes,
  runtime_quotas, runtime_incidents, runtime_incident_links TO runtime_app;
```

PostgreSQL requires an updatable column to take a shared row lock. The
`lock_anchor` check constraint fixes its value at `true`. Keep pin insertion
and policy field updates out of the application role. Neither login should own
the ledger or have permission to rewrite its events. Run partition maintenance
as the table owner in a separate job. The reconciliation job needs read and
update access to `runtime_audit_progress` and read and insert access to the
ledger.

Each node admits up to 100 requests per second, with a limit of 30 per hashed
peer bucket. Configure upstream limits and trusted client IP forwarding for
shared proxies. Rejections before dispatch emit
`[:goodbase, :runtime, :ingress, :denied]` with the operation and reason.
After the initial limiter, the first rejection per operation and reason each
UTC hour also leaves a sample in `runtime_ingress_denials`. Monitor telemetry
for totals. Those samples are best-effort and stay separate from the 1 GiB
ledger. After API authentication and rate limiting, dispatch requires a durable
attempt row, and evidence delivery requires a committed terminal event.

## Give access

The deployment configuration decides what Runtime records. It names no readers.
A superadmin gives access while the application runs, without a restart.

A superadmin needs no approval to open examples in the browser. Open the unit
at `/admin/units`, choose an account under "Slow and failed examples", and
select **Find examples**. The panel says when Runtime is off, when the account
has no examples, and when events were skipped and why. The reason comes from
the ledger columns granted to the application role above. Without that grant,
the panel only says that examples were dropped.

An agent or the CLI reads through an approved login:

1. A superadmin signs in with a named CLI environment and read-only scope:

   ```sh
   goodbase login --env prod --url https://shop.example.com --scopes api:read
   ```

2. A superadmin opens `/admin/runtime`, finds that login by its owner and
   sign-in time, selects **Approve** and names one recorded account. They may
   approve their own login. The login's owner doesn't need to belong to the
   account.
3. The login can read that account for one hour. Approving it again starts a new
   hour. A second account needs its own approval.

The page lists only live logins of superadmins with exactly `api:read`, so
other logins can't be approved. **Revoke** ends access early. Access also ends
when the login signs out or its client is disconnected, when its access token
expires and isn't renewed, and when its owner stops being a superadmin. Runtime
checks all of this before each read and again before it returns anything. A
login keeps its approval when the CLI renews its token. A new sign-in needs its
own approval.

An approval opens only the Runtime reads described here. It gives the login no
other access to the account.

The ledger records who approved or revoked each login, and every read with the
superadmin's user ID. If Runtime can't write that entry, the approval or the
read fails. Service account keys and admin API keys are always refused.

Anyone who takes over a superadmin's account can approve a login. Protect those
accounts, and use the [emergency switch](#provision-rotate-and-revoke) if one
is lost.

## Configure one deployment

Put protected deployment configuration in `app/config/user_app.runtime.exs`.
The release includes this file. Supply identical policy inputs to the
provisioning process and each application boot. Never put a token in the policy.

```elixir
import Config

if config_env() == :prod and System.get_env("GB_OBSERVE") == "1" do
  config :goodbase_runtime, GoodBase.Runtime.Production,
    enabled: true,
    deployment: "shop-prod",
    policy_version: 1,
    accounts: [
      %{
        id: System.fetch_env!("GB_ACCOUNT_ID"),
        aliases: %{{"GoodBaseWeb.AccountSettingsLive", "save"} => "settings.save"},
        rules: [
          %{id: "save-v1", kind: :slow_liveview, action: "settings.save",
            threshold_ms: 750, link: :off}
        ]
      }
    ]

  config :goodbase_runtime, GoodBase.Runtime.Production.Release,
    trusted_tls: true,
    release_id: System.fetch_env!("GB_RELEASE_ID"),
    cursor_key: Base.decode64!(System.fetch_env!("GB_CURSOR_KEY_BASE64"))
end
```

Here `GB_OBSERVE` is an example deployment switch. Use a dedicated random
32-byte cursor key, base64 encoded. Keep the release ID stable across copies
of one release. Use `rules: []` for passive history only. The first matching
rule wins. With `goodbase_issues` selected, `link: :local_performance` opts a
slow event into local attachment. For `link: :existing`, the Runtime collector
supplies a trusted reference for the same LiveView failure when both apps are
selected. Set
`config :goodbase_runtime, :extra_runtime_incident_sinks, local: false`
to disable the optional adapter.

### Record every account

Set `accounts: :all` to record every active account with one set of rules. A
new account is recorded from its first event, without a configuration change or
a restart.

```elixir
config :goodbase_runtime, GoodBase.Runtime.Production,
  enabled: true,
  deployment: "shop-prod",
  policy_version: 2,
  accounts: :all,
  aliases: %{{"GoodBaseWeb.AccountSettingsLive", "save"} => "settings.save"},
  rules: [
    %{id: "save-v1", kind: :slow_liveview, action: "settings.save"}
  ]
```

`rules`, `aliases`, `capture_units` and `capture` sit beside `accounts` here
and apply to every account. `rules` or `capture` is required. With a list of accounts, set them
on each account instead. Runtime rejects a policy that mixes the two. Changing
between a list and `:all` needs a higher `policy_version`, like any other
policy change.

- **Shared limits.** Each account keeps its own limits, such as 200 events a
  second and 50 stored incidents. All accounts together share 60 new incidents
  an hour and 500 stored ones. One busy account can use up to 6 of those 60.
  Once a shared limit is reached, Runtime stores no new incident for any account
  until there is room again.
- **One at a time.** Runtime saves one incident per account at a time, which
  takes about half a second. A second slow or crashed event in that time is
  counted as dropped.
- **Suspension.** A suspended account stops recording within five seconds on
  every node, also when it is in a list. It resumes within about two seconds of
  becoming active again. Until its events expire, at most 60 seconds later, they
  stay in memory, but nobody can read them and Runtime stores nothing from them.
  The same goes for events from a page still open on a deleted account.
- **Access.** Recording an account gives nobody access to it. Each login still
  needs [an approval](#give-access) for each account.

No database grant changes. Each node reads the IDs of accounts that aren't
active every two seconds, which the `SELECT` on `accounts` already allows.

### Capture a unit's operation

To keep examples of a unit from [the feature catalog](../../app/AGENTS.md#add-a-unit-wrap-declare-tag-check),
declare the page event that runs it once, on the unit:

```elixir
entrypoints: [{GoodBaseWeb.AccountUserFormComponent, "save"}]
```

Then say what to capture in the policy, beside `accounts: :all` or inside one
account's settings:

```elixir
capture: %{
  "members.add" => [slow_ms: 750, exceptions: true]
}
```

This keeps an example when the whole page event takes at least 750 ms or
raises. The measured operation may be faster. A rejection or failed return
alone keeps nothing. `mix goodbase.units` prints every unit ID. The default is
no units.

In revision 1 of `members.invite`, malformed addresses and duplicate memberships
both count as `invalid`, a permission denial as `rejected` and a hook veto as
`unknown`. None of these outcomes alone creates an exception issue.

- **Triggers.** Set `slow_ms`, `exceptions` or both. An omitted trigger is off.
  `slow_ms` takes 250 through 5,000 and `exceptions` takes true or false.
- **Refusals.** Runtime refuses the policy and logs the unit and setting for an
  entry with no trigger on, an unknown or repeated option, or a unit that isn't
  in the running build's catalog.
- **What it becomes.** Runtime turns `capture` into rules and `capture_units`
  before computing the digest. Units are sorted by ID, and each gets
  `slow.<unit>` and then `exception.<unit>`, such as `slow.members.add`. One
  settings block holds at most eight rules, so four units with both triggers
  fit. Runtime refuses a ninth rule rather than drop one.
- **Either form.** A settings block uses `capture` or `rules` with optional
  `capture_units`, never both.
- **Unchanged limits.** Sampling, limits, the breaker, access checks and the
  build label still apply. Capture never turns recording on, and it links
  nothing to Issues.

#### Page events

A captured unit's page events are its catalog `entrypoints` and any alias named
after it. An alias for the same `{module, event}` overrides the catalog, so a
plugin that predates entry points can be captured with an alias:

```elixir
aliases: %{{"MyAppWeb.CheckoutLive", "place"} => "orders.checkout"}
```

Name the event that runs the operation, such as `save`, and leave out others,
such as `validate`. Each page event belongs to one unit, and the catalog
refuses a second unit that claims it. Runtime refuses the whole policy, and
logs which unit and why, when a captured unit:

- isn't in the running build's catalog, or its plugin is off
- runs more than one operation, because an example couldn't say which it measured
- has no entry point and no alias, so a unit that only an API or a job runs can't be captured
- names a module that isn't a LiveView or component with `handle_event/3`,
  such as one renamed since the policy was written

Runtime then records nothing for any account. Remove a unit from the policy
before you deploy a build that drops, splits or moves it.

Entry points are read from the running build after the digest is computed, so
a build that moves an entry point keeps the same pin. Runtime can't check the
event name. If every example of a unit is incomplete, its entry point or alias
names an event that doesn't run the operation.

#### Advanced configuration

Write rules yourself for wildcard rules, first-match order, your own rule IDs,
Issues links or passive history:

```elixir
%{
  id: System.fetch_env!("GB_ACCOUNT_ID"),
  aliases: %{{"MyAppWeb.CheckoutLive", "place"} => "orders.checkout"},
  capture_units: ["members.add", "orders.checkout"],
  rules: [
    %{id: "invite-slow-v1", kind: :slow_liveview, action: "members.add"},
    %{id: "checkout-failed-v1", kind: :liveview_exception, action: "orders.checkout"}
  ]
}
```

Rules create incidents: a `:slow_liveview` or `:liveview_exception` rule whose
`action` is the unit ID. `capture_units` only adds bounded operation detail to
the incidents those rules create. An exception rule without an `action`
matches every unit. With `rules: []`, passive history still works but no
incidents are created. Runtime logs a warning naming each unit in
`capture_units` that no rule can match, because its detail would never be kept.

The same rules and units written out have the same digest as `capture`.
Moving between `capture` and rules with other IDs changes the digest, so raise
`policy_version`, then provision and restart.

Give each binary a unique `GOODBASE_BUILD_ID` at compile time. Record the
deployment, Runtime `release_id` and `GoodBase.Instrumentation.build_id()`
together.
Match the build label exactly, including case. Never infer it from the release
ID. Exclude a comparison if a label is missing, `unknown`, inconsistent with
the deployment record or shared by different binaries.

The callback's duration covers the whole page event. The operation's covers
only the measured call. Neither one, nor a successful return, proves that an
outer transaction committed or an email arrived.

- **Triggers.** Only the account's `slow_liveview` and `liveview_exception`
  rules create incidents. A rejected or failed operation does not create one
  by itself, and `rules: []` creates none.
- **Privacy.** Operation detail holds the operation name and revision, build
  label, duration, outcome and completion time, or only a status when the
  operation is incomplete or ambiguous. It never includes form values,
  such as an invited email or selected roles, or SQL text, return values or
  error text. The setting grants no
  access. Readers still need [an approval](#give-access), and the detail
  expires with its incident.
- **Aggregates.** The totals in
  [GoodBase Observability](../../app/apps/goodbase_observability/README.md) are
  collected separately. Neither feature enables the other. Do not expect
  their counts to match, because incidents hold only triggered events.
- **Builds.** Operation detail from a build labeled `unknown` is excluded.
  Set `GOODBASE_BUILD_ID` when compiling the release.

Runtime keeps this detail privately on the callback until eviction. Only a
matching incident retains a copy, under the internal `prod-operation-v1`
projection. Existing `runtime.production.v1` responses still use `prod-v1`
and omit the operation detail.

#### Turn capture on

Deploy readers before writers:

1. Deploy a release that supports `prod-operation-v1` to every node, with the
   setting omitted. Older releases reject a policy containing `capture_units`,
   even when its list is empty. Releases without entry points also reject
   `capture`; give them the explicit form with an alias for each unit.
2. Confirm that no older release is still serving.
3. List the units, raise `policy_version`, then provision and restart
   as described in [Provision, rotate and revoke](#provision-rotate-and-revoke).

Omitting the key and setting it to `[]` produce the same digest, and the order of
the units doesn't matter. Adding or removing a unit changes the digest.
Provisioning that change under the same generation
returns `:conflict`.

#### Roll back

The first supported release is the compatibility baseline. Rolling back to a
release from before it, including any release with the older account-scoped
Runtime schema, is unsupported: such a release cannot start Runtime on the
current schema, and Goodbase does not test it. Roll back only to a supported
release that reads every stored projection. To leave capture, remove `capture`
and `capture_units`, raise `policy_version`, provision and restart; let
retention expire enriched incidents rather than deleting or relabelling them.
When a later release changes the Runtime schema, it adds a targeted upgrade
test against the actual previous supported build first.

#### Watch the breaker

Per-handler cost is gated in `just bench check`. No command measures the
end-to-end save cost with both collectors on. The breaker test
(`goodbase_runtime/test/goodbase/runtime/production/breaker_page_test.exs`)
trips the breaker on a real invitation save and checks that capture resumes
after the probe.

The production breaker judges whole callbacks, not single handler calls. Each
tracked LiveView or component callback (a root) adds up the time Runtime's
handlers spend on its start, queries, invitation operation and terminal event.
The terminal handler records that total once, in the 10-second window it
entered. A window is above the limit when at least 3 of its roots, and more
than 1% of them, spent over 2 ms in Runtime handlers. At a few saves per second
a window holds about 40 roots, so the minimum keeps one slow save from counting.
Two consecutive closed windows above the limit trip the breaker for a 60-second
cooldown. The following 10-second probe admits half of the roots and closes the
breaker only when it records at least one root and is not above the limit.
Recorder memory at or above 32 MiB trips it at once. Queries and operations
outside a tracked callback, and callbacks that never reach their terminal event,
record nothing.

`GoodBase.Runtime.Production.Collector.status/0` reports the `roots`,
`roots_over_limit`, `runtime_ns` and `verdict` for the latest window in
`last_window`, and the per-root limit in `limit_ns`. `suppressed_events`
counts handler invocations while the breaker is open or a probe has expired
and awaits its check, including queries outside a tracked callback, although
those queries never count toward a window. `suppressed_callbacks` is the original name for
the same counter. Use `rejected_roots` for skipped or interrupted roots
by reason and `staged_rows_shed` for queued rows discarded by the breaker.
These counters measure different units. Do not add them to estimate lost saves.

## Provision, rotate and revoke

Run a separate release eval with the operator database login and the intended
configuration. Provision before starting the application with its own login.
Check the nested return value so a rejected change fails the command.

```sh
bin/goodbase eval '
  Application.load(:goodbase)
  Application.load(:goodbase_runtime)
  alias GoodBase.Runtime.Production
  options = Application.fetch_env!(:goodbase_runtime, Production)
  {:ok, {:ok, result}, _} = Ecto.Migrator.with_repo(GoodBase.Repo, fn _ ->
    Production.Operator.provision(options, :absent)
  end)
  IO.inspect(result)
'
```

An exact retry returns `:unchanged`. To rotate from generation 1, increase
`policy_version`, update the configuration, and call
`Production.Operator.provision(options, 1)` in the same wrapper. Start the new
boots with that configuration. Mismatched pins fail closed.

For emergency revocation, run `Production.Operator.disable("shop-prod", 1)`
with the current generation in the wrapper. Readers recheck authorization at
delivery. Each node holds one lease for all its accounts. The lease renews every
two seconds and expires after five. A temporary store failure prompts a retry
within that five-second window. A revoked or expired lease stops collection for
every account on that node and ends the generation, as does the exit of a
required service. A node registers once for all accounts, retries on the next
heartbeat and disappears from discovery after 15 seconds without renewal. Remove the activation switch for later disabled boots.
To restore access, provision a higher generation and restart with matching
configuration. Restart after fixing a failed boot prerequisite as well.

## Investigate

Use the named CLI environment from [Give access](#give-access) with an HTTPS
origin. Name the account with `--account`, or leave it out to use the one from
`login --account`. Remove `default_account` from the CLI config and unset URL,
account, API key, OAuth client ID and secret, header, timeout, and config
overrides. The CLI trusts only public certificate authorities for these reads.
Choose `incident`, `investigation`, or `verification` as the reason. In Bash,
set the IDs from the earlier list results.

```bash
flags=(--production --env prod --account acme --deployment shop-prod --reason investigation --json)
goodbase runtime nodes "${flags[@]}"
goodbase runtime observations --node "$NODE" --action settings.save "${flags[@]}"
goodbase runtime observation "$OBSERVATION" --node "$NODE" "${flags[@]}"
goodbase runtime incidents --action settings.save "${flags[@]}"
goodbase runtime incident "$INCIDENT" "${flags[@]}"
```

These commands send GET requests under `/api/v1/runtime/production`. List
limits range from 1 to 25. Observations and incidents accept a returned cursor
with the same filters. Incidents also support `--occurrence UUID` when the sink
supports reverse lookup. Every request requires
`Authorization: Bearer <access token>`, `X-Goodbase-Account: <slug>`,
`X-Runtime-Deployment`, and `X-Runtime-Reason`. The CLI sends all four headers.

### Search one operation's examples

Apply both Runtime ledger migrations and the retention migration before serving
the endpoint. Retry if a short lock timeout fires. Reapply the operator grant
above for the two new pin columns. Use the upgraded operator for all subsequent
policy changes, even during an application rollback. Older operators cannot
track retention increases. Keep the wider ledger checks on rollback so the
ledger can retain example searches.

Append the filters copied from
**Admin → Observability → Investigate in Runtime** to the following command,
replacing the sample operation, build and times:

```bash
goodbase runtime operation-examples --production --env prod --account acme \
  --deployment shop-prod --reason investigation \
  --operation orders.checkout --outcome failed --build web+42 \
  --from 2026-12-24T11:00:00Z --to 2026-12-24T11:30:00Z
```

`GET /api/v1/runtime/production/operation-examples` requires the
`investigation` reason and takes these filters:

| Filter | Meaning |
| --- | --- |
| `operation` | The measured operation, such as `members.invite`. This isn't the unit's ID. Required. |
| `revision` | The operation's revision. Required in HTTP. The CLI's `--revision` defaults to 1. |
| `from`, `to` | Closed UTC minutes spanning at most seven days. The start is inclusive and the end exclusive. Required. |
| `outcome` | `success`, `accepted`, `invalid`, `rejected`, `cancelled`, `failed`, `unknown` or `exception`. Omit it for all of them. |
| `build` | A case-sensitive build label. Omit it to search every build. Each example names its own in `operation.build_id`. Encode a literal `+` as `%2B` in a direct HTTP query. |

Omit `build` first when you don't know the label. A mistyped operation or build
returns an empty page, the same as an operation with no examples. The default
page holds 10 examples. Repeat the same filters and limit with `--cursor` within
60 seconds for the next page.

`runtime.operation_examples.v1` reports the requested window and the part
eligible under the current retention policy. A null searchable window means
the entire window expired. Increasing retention cannot recover old rows. Runtime
marks windows reaching before an increase or an existing pin's migration as
`incomplete` until that history ages out. Each example matches the operation completion time, even
if its handler crossed a minute boundary. The release ID can differ from
the build label. Use `goodbase runtime incident "$INCIDENT" "${flags[@]}"`
for the enclosing handler's query evidence and Issues link status.

Only triggered incidents with complete timing qualify. An empty page says
nothing about the failure rate. Check coverage gaps before interpreting the
examples. If access or audit fails, repeat the search after resolving the
error. Do not treat a failed request as an empty page.

- `dropped` means this node observed a suppressed event of this unit during
  this boot. Audit flushes preserve this history. Each account keeps 512 recent
  operation, build and minute buckets and merges older ones into one possible loss
  interval. That interval matches every operation and build, and a drop without
  detail matches every build. Other
  nodes, previous boots and events lost before admission are outside this signal.
- `source_absent` means an incident could have run this operation without timing
  it. Runtime rules out other actions only for the current policy, and only when
  that policy captures the operation.
- `incomplete` also covers pending or abandoned claims of this unit. Until sealing,
  Runtime cannot determine the build or callback start, so a callback ending
  after the window could overlap it. The response never includes claim details.
- If matching incidents change between pages, `expired` signals losses and
  `incomplete` signals additions. A replacement can produce both. Restart the
  search for a fresh view.

### Response status

| Status | Meaning |
| --- | --- |
| 400 | The account header is missing, a parameter or header is invalid, or a cursor expired or no longer fits. Cursors expire after 60 seconds and bind to the access token, so start the list again after a renewal. |
| 401 | The token is unknown, expired, or revoked. Renew an expired token to keep its grant ID. If the login has ended, sign in again and have a superadmin approve the new one. |
| 403 | The caller isn't a superadmin, used a service account or admin key, used a token with other scopes, or has no current approval for this account. A request the application doesn't see as HTTPS also gets an empty 403, before any other check. |
| 404 | The account, observation, or incident is unknown, or Runtime is not published. |
| 409 | The node runs an incompatible Runtime version. |
| 429 | The caller reached a read limit. |
| 503 | The database, policy, audit ledger, or node is unavailable. Retry with the same token. |
| 504 | The read exceeded its deadline. |

Use the exact boot ID from discovery. Without an authenticated, encrypted
forwarding adapter, discovery is partial and history reads stay local to the
responding boot. Pin requests to that boot at the ingress.

Check coverage before drawing conclusions. History lasts at most 60 seconds,
and the ring buffer can evict entries earlier. A missing timing sample can make
a total unknown. Partial sources, sampling, or overload can leave gaps.
An event's `at` is when it was recorded, so a query or a finished handler ended
then. `shape`, `top_shape` and the queue, decode and total times are always null
for incidents, because Runtime doesn't store them. Production omits SQL text, query equality, and workspace paths. Incident
evidence contains bounded counts and expires within 24 hours.

## Schedule maintenance and verify

- Run `GoodBase.Runtime.Production.Audit.Maintenance.partitions(7)` daily as
  the table owner. Migrations create today's and tomorrow's partitions in UTC.
  Maintenance provisions partitions ahead and removes expired denial samples
  and whole partitions past 90 days. Retry maintenance after lock contention.
  Run `GoodBase.Runtime.Production.Audit.Maintenance.reconcile()` every minute
  to close interrupted audit attempts.
- The active incident service runs retention while collection is active. Keep a
  separate minute job running when collection stops. Call
  `Production.Operator.sweep(options)` with the last valid policy and a
  maintenance login that has quota, incident, and ledger access. For a removed
  account, call `Production.Operator.sweep(options, account_id)` with the new
  active policy that omits that account and a login with permission to lock the
  pin. It returns `:forbidden` for an account the policy still records. With
  `accounts: :all` that is every account, so their incidents leave only when
  they expire. Repeat full batches until drained. Each call processes up to 100
  incidents. Alert on errors.
- Before rollout, test real ingress, restricted logins, load shedding, audit
  capacity, and retention on representative deployment hardware.
