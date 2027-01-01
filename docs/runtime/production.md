# GoodBase Runtime in production

Production Runtime is off by default. When enabled, it exposes five audited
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
GRANT SELECT, INSERT, UPDATE (generation, digest, enabled)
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

`rules` and `aliases` sit beside `accounts` here and apply to every account.
`rules` is required. With a list of accounts, set them on each account instead. Runtime rejects a policy that mixes the two. Changing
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
