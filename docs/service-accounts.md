# Service accounts

A service account is an identity for software. It belongs to one account, holds its own permissions and has no password, email, session, membership or role. Use one when work should continue after the person who set it up leaves.

A service account acts in two ways:

- **From outside**, with an API key or an OAuth access token sent to the JSON API, the account's MCP endpoint, or an optional app such as PgRest.
- **Inside Goodbase**, when a trusted resolver loads it to run a job. The [CDC resolver](https://github.com/agoodway/goodbase-plugin-cdc/blob/main/docs/cdc/service-workflows.md) and inbound webhook actions work this way. See [Trusted execution](#trusted-execution).

People sign in with OAuth instead. An app that turns `GoodBase.Oauth` off leaves them without API access: the JSON API, MCP, PgRest, Realtime and Runtime production reads then accept no person's token. Service accounts cannot use [OAuth clients](#oauth-clients) then either. API keys are not affected. [GoodBase.ServiceAccounts](../app/apps/goodbase/lib/goodbase/service_accounts.ex) manages identities and [GoodBase.ServiceAccounts.Credentials](../app/apps/goodbase/lib/goodbase/service_accounts/credentials.ex) manages their API keys and OAuth clients.

## Create one and give it a key

In the dashboard, open `/dashboard/accounts/<slug>/service-accounts`. Create the service account, change its permissions, then choose New credential and the type API key. The key is shown once.

From the CLI, sign in as a person first:

```sh
goodbase login --url https://app.example.com --account acme
goodbase service-accounts create --body '{"name":"Export","purpose":"Nightly export"}'
goodbase service-accounts permissions <id> --body '{"permissions":["files:view"],"lock_version":1,"reason":"Reads files"}'
goodbase service-accounts credential create <id> --body '{"name":"CI","scopes":["api:read"],"expires_at":"2027-06-30T00:00:00Z"}'
```

From Elixir, use an account-loaded scope of a signed-in member:

```elixir
alias GoodBase.ServiceAccounts
alias GoodBase.ServiceAccounts.Credentials

{:ok, export} = ServiceAccounts.create(scope, %{name: "Export", purpose: "Nightly export"})

{:ok, export} =
  ServiceAccounts.replace_permissions(scope, export.id, ["files:view"],
    lock_version: export.lock_version,
    reason: "Reads files"
  )

{:ok, _credential, token} =
  Credentials.create_api_key(scope, export.id, %{
    name: "CI",
    scopes: ["api:read"],
    expires_at: DateTime.add(DateTime.utc_now(), 90, :day)
  })
```

## Who can manage them

| Permission | Allows |
| --- | --- |
| `service_accounts:view` | List and read service accounts and their credentials |
| `service_accounts:manage` | Create, edit, suspend and revoke service accounts. Create and revoke keys and OAuth clients |
| `service_accounts:delegate` | With manage, change permissions and resume |

Only Owner has these by default. The manager must be a live member of the account. Impersonation, admin keys, service accounts and internal executions are refused, so a service account cannot create another one or a credential.

To assign a permission, resume a service account or create a credential for it, the manager must hold every permission it ends up with. Anyone with manage can suspend or revoke, whatever the service account holds.

## The two permission lists

A service account never holds more than its account allows, and an installation lists which permissions service accounts may use at all. There are two lists, because running inside Goodbase and calling from outside carry different risks.

```elixir
config :goodbase, GoodBase.ServiceAccounts,
  safe_permissions: ["files:view", "tickets:view"],
  external_permissions: ["files:view", "files:upload", "files:delete", "tickets:view"],
  max_credentials_per_service: 25
```

| | `safe_permissions` | `external_permissions` |
| --- | --- | --- |
| Applies to | Internal executions | Requests with an API key or an OAuth token |
| Result in `fetch/2` | `effective_permissions` | `external_effective_permissions` |
| Default | `[]` | `["files:view", "files:upload", "files:delete"]` |
| May contain | Product permissions, `files:view`, `support:paid_reply`, `search:paid_embed` | Product permissions, `files:*`, `webhooks:view`, `webhooks:manage`, `crm:view`, `crm:edit`, `crm:delete`, `crm:export`, `webrtc:join`, `webrtc:manage` |

Product permissions are the ones your app adds under `features:` in `config :goodbase, GoodBase.Authorization`. Permissions of an optional app count only once they are in the permission catalog. Most optional apps add theirs when installed. Webhooks needs a [config line](../app/README.md#webhooks). `files:*` in the table means the four `files:` permissions. Wildcards are not accepted in either list.

Setting a list replaces its default, so repeat the defaults you want to keep. An unknown or ineligible name stops the app at boot. `external_permissions` refuses every name that starts with `account:`, `members:`, `roles:`, `service_accounts:`, `spending:`, `plugins:`, `runtime:` or `agent:`.

A manager can assign any permission in either list. What takes effect is the overlap of three sets: the assigned permissions, what the account may use, and the list for that kind of use. Both effective lists are empty while the service account is suspended or revoked.

A service account with `webhooks:manage` can read and rotate the signing secrets of outbound endpoints. If one of its credentials leaks, revoke it and rotate those secrets too.

## API keys

A key has a name, scopes and an expiry date, which is required. The scopes are `api:read`, `api:write`, `mcp:read` and `mcp:write`, and any your app registers for the `:service_credential` target. Write does not include read. Goodbase stores a SHA-256 hash of the key, so it cannot show the key again.

A request passes three checks. The key needs the scope the route or tool asks for. The route or tool must accept service accounts. The service account must have the permission in `external_effective_permissions`. All three are read on every request. For the MCP endpoint, the account's allowed permissions must also include `mcp:connect`. The service account does not need that permission itself. Without it in the account's list, the endpoint answers 404, as it does for people. See [JSON API](../app/README.md#json-api) and [OAuth and MCP](../app/README.md#oauth-and-mcp).

A key works only in its own account. Do not send `X-Goodbase-Account` with one: the API answers 400.

Keys start with `sk_sa_`. Set your own prefix with:

```elixir
config :goodbase, GoodBase.ServiceAccounts.Credential, api_key_prefix: "acme_sa_"
```

A prefix has letters, digits and underscores, ends in an underscore, and must not overlap the other credential prefixes. Changing it stops existing keys from being recognized.

`Credentials.list_credentials/3` lists keys without their secrets. `Credentials.revoke_credential/3` stops a key at once and can be repeated. To replace a key, create the new one, move the client over, then revoke the old one.

## OAuth clients

An OAuth client is the other kind of credential. The software keeps a client ID and a secret, and trades them for an access token that lasts 15 minutes by default. Only the token goes to the API. Use one when you want the long-lived secret sent to a single endpoint, or when your HTTP library already supports the OAuth `client_credentials` grant. An API key is simpler.

### Create one

In the dashboard, open the service account at `/dashboard/accounts/<slug>/service-accounts` and choose New credential, then the type OAuth client. Copy the client ID and the client secret. The secret is shown once, with a `curl` command for each endpoint the client can ask a token for. The type is offered only while `GoodBase.Oauth` is on.

Over the JSON API, send a person's OAuth access token that has `api:read` and `api:write`:

```sh
curl https://app.example.com/api/v1/service-accounts/$SERVICE_ACCOUNT_ID/credentials \
  -H "Authorization: Bearer $PERSON_TOKEN" \
  -H "X-Goodbase-Account: acme" \
  -H "Content-Type: application/json" \
  -d '{"kind":"oauth_client","name":"CI","scopes":["api:read"],"expires_at":"2027-06-30T00:00:00Z"}'
```

The answer holds `client_id` and `client_secret` in `data`. The secret cannot be read again. `expires_at` is optional here: without it the client works until it is revoked. From the CLI, pass the same body to `goodbase service-accounts credential create <id> --body`.

From Elixir, `Credentials.create_oauth_client/3` takes the same arguments as `create_api_key/3` and returns `{:ok, credential, secret}`. The client ID is `credential.oauth_client_id`.

Secrets start with `gbsa_sec_`. Change that with `oauth_secret_prefix:`, next to `api_key_prefix:`. Goodbase stores a SHA-256 hash of the secret.

### Get a token

```sh
curl https://app.example.com/oauth/token \
  -u "$CLIENT_ID:$CLIENT_SECRET" \
  -d grant_type=client_credentials \
  -d scope=api:read \
  --data-urlencode "resource=https://app.example.com/api/v1"
```

```json
{"access_token": "...", "token_type": "bearer", "expires_in": 900, "scope": "api:read"}
```

The client ID and secret can also go in the body as `client_id` and `client_secret`. Separate several scopes with spaces. `scope` is required and may name only scopes that the client has.

`resource` is required and says where the token works:

| `resource` | Scopes | Works at |
| --- | --- | --- |
| `<issuer>/api/v1` | `api:read`, `api:write` | The JSON API and optional apps such as PgRest |
| `<issuer>/accounts/<slug>/mcp` | `mcp:read`, `mcp:write` | The MCP endpoint of the service account's own account |

The issuer is the server's public URL, as `/.well-known/oauth-authorization-server` gives it. A token for one resource does not work at the other. For MCP you can post to `/accounts/<slug>/oauth/token` instead, which fills in `resource`.

Send the token as `Authorization: Bearer <token>`. As with a key, leave out `X-Goodbase-Account`. The three checks under [API keys](#api-keys) apply to every request. WHIP and WHEP accept keys only.

### Lifetime

A token lasts 900 seconds by default ([configurable](../app/README.md#token-lifetimes)), or until its client expires if that is sooner. Use `expires_in` from the answer. There is no refresh token: ask for another token the same way. Keep a token and reuse it, because token requests are [limited](#limits). When the API answers 401 before the token should have expired, ask for a new one once. If that also fails, the client was stopped.

The [CLI](../clients/cli/README.md#oauth-clients) does all this with `--client-id` and `--client-secret`.

### Rotate and revoke

A client's secret cannot be changed. To replace it, create a second client with the same scopes, move the software over, then revoke the first one. Both work in the meantime.

`Credentials.revoke_credential/3`, `DELETE /api/v1/service-accounts/{id}/credentials/{credential_id}` and the dashboard revoke a client for good. Its tokens stop working at once.

To end a single token early, for example when a job finishes, the client can revoke its own:

```sh
curl https://app.example.com/oauth/revoke \
  -u "$CLIENT_ID:$CLIENT_SECRET" -d "token=$ACCESS_TOKEN"
```

The answer is an empty 200, also for a token that is unknown or belongs to another client. Those stay as they are.

### Errors

The token endpoint answers errors as `{"error": "...", "error_description": "..."}`:

| Status | `error` | Meaning |
| --- | --- | --- |
| 400 | `invalid_request` | The client ID is missing or is not a UUID |
| 400 | `invalid_scope` | `scope` is missing, or names one that the resource does not offer or the client does not have |
| 400 | `invalid_target` | `resource` is missing, unknown or belongs to another account, or it is the MCP endpoint and MCP is off for the installation or the account |
| 401 | `invalid_client` | Unknown client or wrong secret, or the client, service account or account is expired, suspended or revoked |
| 429 | `rate_limited` | Wait for the seconds in `retry-after` |
| 503 | `temporarily_unavailable` | Try again |

### Limits

API keys and OAuth clients that are still active count together towards `max_credentials_per_service`, 25 by default.

Token requests are counted per minute in two rate limits that superadmins can change at `/admin/settings`. `:oauth_token` allows 60 requests per IP address to the token, revoke and introspect endpoints together. `:oauth_token_client` allows 30 for a client ID from one IP address, counted before the secret is checked, and 30 for the client from all addresses, counted once the secret is verified. So someone who knows only the client ID cannot use up the client's own limit.

## Changing permissions affects live credentials

A credential holds no permissions of its own. When you add a permission to a service account, every live key and OAuth token of that service account can use it from its next request. The dashboard warns about this before you save. The event and audit record list the added names as `widened_permissions` when a live credential exists. If only one client should have the new permission, create a second service account for it.

## Suspend, resume and revoke

| Change | API keys | OAuth clients | Internal executions |
| --- | --- | --- | --- |
| Suspend the service account | Refused with 401 until resume | Tokens stop for good. New ones are refused until resume | Existing grants stop for good |
| Suspend the account | Refused with 401 until the account is active again | Tokens stop for good. New ones are refused until the account is active again | Existing grants stop for good |
| Replace permissions | Use the new set from the next request | Tokens use the new set from the next request | Existing grants stop for good |
| Revoke a key or client | That key stops for good | That client and its tokens stop for good | Not affected |
| Revoke the service account | All its keys are revoked for good | All its clients are revoked for good | Existing grants stop for good |

Suspending is a pause for credentials: the same key, or the same client ID and secret, works again afterwards. Internal execution grants are tied to the service account's generation number. Permission changes, stops, resumes and account suspension raise it, so a job that was bound before needs a fresh grant. Suspending the account also raises it for service accounts that were already suspended.

Resume checks the permissions again. If one is no longer in either list, `resume/3` returns `{:error, {:permissions_not_offered, names}}`. It returns `{:error, :unauthorized}` when the caller lacks `service_accounts:delegate` or does not hold one of the assigned permissions, including one the account may no longer use. Replace the permissions first, then resume.

A revoked service account keeps its ID and history but cannot come back.

## Elixir functions

Call these with an account-loaded member scope, outside a transaction. Inside one, changes return `{:error, :nested_transaction}`.

| Call | Notes |
| --- | --- |
| `list(scope, limit: 25, after: cursor)` | Returns `{:ok, %{entries: services, next_cursor: id_or_nil}}` in ID order, revoked ones included. The limit is 1 to 100. |
| `fetch(scope, id)` | Returns `{:ok, service}` with sorted `assigned_permissions`, `effective_permissions` and `external_effective_permissions`. |
| `create(scope, %{name: name, purpose: purpose})` | Starts active with no permissions. Atom keys only. The name is trimmed and must be unique among service accounts that are not revoked, ignoring case. |
| `update(scope, id, attrs, opts)` | Accepts `:name`, `:purpose` and `:daily_usd_cents`. Changing the spending cap also needs `spending:manage`. Zero blocks paid calls and `nil` removes the cap. |
| `replace_permissions(scope, id, names, opts)` | Replaces the full set. An unchanged set changes nothing. |
| `suspend/3`, `resume/3`, `revoke/3` | Take the scope, ID and options. |

`opts` must be exactly `[lock_version: service.lock_version, reason: "Quarterly review"]`. The reason is 1 to 200 characters. It is stored in the event log, so keep secrets out of it. Repeating a finished stop with the same version and reason returns the current record.

Errors are `{:error, changeset}` or one of `:unauthorized`, `:not_found`, `:stale`, `:invalid_transition`, `:invalid_fields`, `:invalid_options` and `:nested_transaction`. `create_api_key/3` and `create_oauth_client/3` can also return `:service_account_inactive` and `:credential_limit`.

## JSON API

A person manages service accounts at `/api/v1/service-accounts` with their own OAuth token and `X-Goodbase-Account: <slug>`. Reads need `api:read` and changes need `api:write`. Service accounts get 403.

| Route | Body |
| --- | --- |
| `GET /service-accounts` | Query: `limit`, `after`. The answer has `next_after`. |
| `POST /service-accounts` | `name`, `purpose` |
| `GET /service-accounts/{id}` | |
| `PATCH /service-accounts/{id}` | `name`, `purpose` or `daily_usd_cents`, with `lock_version` and `reason` |
| `PUT /service-accounts/{id}/permissions` | `permissions`, `lock_version`, `reason` |
| `POST /service-accounts/{id}/suspend`, `/resume`, `/revoke` | `lock_version`, `reason` |
| `GET /service-accounts/{id}/credentials` | |
| `POST /service-accounts/{id}/credentials` | `name`, `scopes`, `expires_at`. The answer holds the key in `data.token`. |
| The same, for an [OAuth client](#oauth-clients) | `kind: "oauth_client"` (the default is `"api_key"`), `name`, `scopes`, and optionally `expires_at`. The answer holds `data.client_id` and `data.client_secret`. |
| `DELETE /service-accounts/{id}/credentials/{credential_id}` | |

A person can give a credential only the scopes their own token has. `api:read` also covers `mcp:read`, and `api:write` covers `mcp:write`. A stale `lock_version`, an inactive service account or a full credential list answers 409, and so does asking for an OAuth client while `GoodBase.Oauth` is off. An unknown `kind` answers 422.

## Letting service accounts use your app

1. Add the permission to `external_permissions` for API keys and OAuth clients, `safe_permissions` for internal executions, or both.
2. An API route, MCP tool or PgRest resource with a `permission:` accepts service accounts. Add `service_account: false` to keep one for people only. With `permission: nil`, service accounts are refused unless you add `service_account: true`.
3. Check that the code under it does not need `scope.user`. It is `nil` for a service account. `GoodBase.Accounts.Scope.principal/1` tells you who is acting.
4. If your app adds to the scope with a loader, register one for service accounts too. The `:api` and `:mcp` loaders do not run for them:

   ```elixir
   config :goodbase, GoodBase.ServiceAccounts, loaders: [MyApp.ServiceScopeLoader]
   ```

   The module implements `load_scope(scope, :service_account)`. Only the assigns it adds are kept.

Service accounts cannot open the API socket, so they cannot use [change subscriptions](realtime-oauth.md) or other channels. Paid work with an API key or OAuth token is refused. Internal executions can spend within [spending limits](spending.md).

## Events and audit

Every change writes a row to `service_account_events` and calls `GoodBase.Audit.log/4` in the same transaction. If either fails, the change is rolled back. The audit actions are `service_account.created`, `.updated`, `.permissions`, `.suspended`, `.resumed` and `.revoked`, and `service_account_credential.created` and `.revoked`. What a service account does is recorded with the actor `service:<id>`. Deleting the account deletes its events.

## Trusted execution

[Authorization.Execution](../app/apps/goodbase/lib/goodbase/authorization/execution.ex) defines the behaviour for code that runs work as a service account or as a member. Register resolvers under a key:

```elixir
config :goodbase, GoodBase.ServiceAccounts,
  resolvers: [my_jobs: MyApp.JobResolver]
```

Boot checks that the callbacks exist and the permission lists are valid.

Call `Authorization.load_execution_scope(account_id, principal, {resolver_key, opaque_ref})`. The resolver must check the stored execution, grant, target and run. Its `resolve_execution/1` returns `{:ok, grant}` or an error. The grant is a map with atom keys:

- `account_id` and `principal`, which is `{:service_account, uuid, generation}` or `{:membership, membership_uuid}`. A membership grant also needs `user_id`.
- `grant_id` as a nonempty string, a positive `generation`, a nonblank `purpose`, a nonempty `ceiling` list of catalog permissions, and a `constraints` map.
- Optionally `expires_at` as a UTC DateTime, `status` equal to `:active`, and `required_loaders` as a list of registered service loader modules.

Every authorization reloads the grant and the live principal. The resolver must return `:ok` from `authorize_resource(scope, permission, resource, constraints)`, also when the resource is `nil`. It must prove that the grant covers this resource. Core also compares the account ID when the resource has one, and applies the configured policies. A missing grant, an expired grant or a policy that cannot decide means refusal. A resolver may return `{:error, :unavailable}` for a failure worth retrying.

Use `Authorization.permission_transaction/3` or `/4` for protected writes. Successful writes by an execution add an event to the account's execution log in the same transaction. Use opaque, non-secret execution and grant IDs. Names, purpose text, resources and constraints are left out of the events.

Recheck authority right before a call to another system. A revocation after that check can still race the call, so your code must record and reconcile work in flight.
