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
4. Choose who may read. A reader is a confirmed member who signed in with
   OAuth and holds an access token with only the `api:read` scope. Every reader
   needs `runtime:inspect` in the account, and incident reads also need
   `runtime:incidents`. The endpoint refuses service account keys and admin API
   keys. See [Allow a reader](#allow-a-reader).

The running application needs its usual account access, schema usage, access to
Runtime's node, quota, incident, and link tables, and permission to append to
the ledger. To verify a reader, it also reads the sign-in and account tables.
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
GRANT SELECT, INSERT, UPDATE, DELETE ON runtime_nodes, runtime_quotas,
  runtime_incidents, runtime_incident_links TO runtime_app;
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

## Allow a reader

The policy identifies each reader by the ID of their OAuth grant. Each sign-in
creates one grant.

1. The reader signs in with a named CLI environment:

   ```sh
   goodbase login --env prod --url https://shop.example.com --scopes api:read --account acme
   ```

   The command prints the grant ID. `goodbase me --env prod` prints it again,
   and `GET /api/v1/me` returns it as `data.credential.grant_id`.
2. The operator adds that ID to `readers` for the account, raises
   `policy_version`, provisions the policy, and restarts the application with
   that configuration.
3. Access ends at `until` or when the access token expires, whichever comes
   first. `until` can be at most one hour after `issued_at` for an agent and
   eight hours for a human.

The grant ID stays the same when the CLI renews its token. Signing in again
creates a new ID that the server refuses until the operator lists it. Signing
out, revoking the client, or losing the membership or permission ends access
at once, even if the policy still lists the grant.

The same grant ID may appear under several accounts when the reader is a member
of each. It must be unique within one account. Collection does not depend on
readers. Each account has a separate lease.

## Configure one deployment

Put protected deployment configuration in `app/config/user_app.runtime.exs`.
The release includes this file. Supply fixed UTC timestamps and identical
policy inputs to the provisioning process and each application boot. Reading
the clock during configuration would change the policy digest. The grant ID is
not a secret. Never put an access token in the policy.

```elixir
import Config

if config_env() == :prod and System.get_env("GB_OBSERVE") == "1" do
  {:ok, issued, 0} = DateTime.from_iso8601(System.fetch_env!("GB_READER_FROM"))
  {:ok, until, 0} = DateTime.from_iso8601(System.fetch_env!("GB_READER_UNTIL"))

  config :goodbase_runtime, GoodBase.Runtime.Production,
    enabled: true,
    deployment: "shop-prod",
    policy_version: 1,
    accounts: [
      %{
        id: System.fetch_env!("GB_ACCOUNT_ID"),
        readers: [
          %{grant_id: System.fetch_env!("GB_READER_GRANT_ID"), actor: :agent,
            rights: [:history, :incidents], issued_at: issued, until: until}
        ],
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
delivery. Each lease renews every two seconds and expires after five. A
temporary store failure prompts a retry within that five-second window. A
revoked or expired lease stops collection for that account, while other
accounts keep collecting as long as their own leases stay valid. The generation
stops when the last lease ends or a required service exits. A node retries
registration on the next heartbeat and disappears from discovery after 15
seconds without renewal. Remove the activation switch for later disabled boots.
To restore access, provision a higher generation and restart with matching
configuration. Restart after fixing a failed boot prerequisite as well.

## Investigate

Use the named CLI environment from [Allow a reader](#allow-a-reader) with an
HTTPS origin. The account comes from `login --account`. Remove
`default_account` from the CLI config and unset URL, account, API key, OAuth
client ID and secret, header, timeout, and config overrides. The CLI trusts
only public certificate authorities for these reads. Choose `incident`,
`investigation`, or `verification` as the reason. In Bash, set the IDs from
the earlier list results.

```bash
flags=(--production --env prod --deployment shop-prod --reason investigation --json)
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
| 401 | The token is unknown, expired, or revoked. Renew an expired token to keep its grant ID. If the grant has ended, sign in again and have the operator list the new grant ID. |
| 403 | The caller used a service account or admin key, used a token with other scopes, lacks a required permission, or holds a grant the policy does not allow. |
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
Production omits SQL text, query equality, and workspace paths. Incident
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
  pin. Repeat full batches until drained. Each call processes up to 100
  incidents. Alert on errors.
- From the repository root, run
  `app/apps/goodbase_runtime/test/acceptance/release.sh` on a development
  machine with the release dependencies and PostgreSQL tools. It rebuilds the
  local release, creates a private disposable cluster, checks pin privileges
  with separate roles, and exercises disabled, authorized, and revoked requests
  through the Phoenix endpoint in-process.
- Before rollout, test real ingress, restricted logins, load shedding, audit
  capacity, and retention on representative deployment hardware. The local
  release test does not measure that capacity.
