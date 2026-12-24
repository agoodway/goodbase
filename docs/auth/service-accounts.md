# Service accounts

A service account is an identity for software. It belongs to one account, holds its own permissions, and has no password, email, session, membership, or role. Use a service account when automated work should keep running after the person who set it up leaves.

A service account acts in two ways:

- **From outside.** Software authenticates with an API key or an OAuth access token sent to the JSON API, the account's MCP endpoint, or an optional app such as PgRest.
- **Inside Goodbase.** A trusted resolver loads the service account to run a job. The [CDC resolver](../features/cdc/service-workflows.md) and inbound webhook actions work this way. See [Trusted execution](#trusted-execution).

People sign in with OAuth instead. When an app turns `GoodBase.Oauth` off, people lose API access, and the JSON API, MCP, PgRest, Realtime, and Runtime production reads accept no human OAuth token. Service accounts cannot use [OAuth clients](#oauth-clients) while OAuth is off either, though API keys keep working. [GoodBase.ServiceAccounts](../../app/apps/goodbase/lib/goodbase/service_accounts.ex) manages identities and [GoodBase.ServiceAccounts.Credentials](../../app/apps/goodbase/lib/goodbase/service_accounts/credentials.ex) manages their API keys and OAuth clients.

## Create one and give it a key

In the dashboard, open `/dashboard/accounts/<slug>/service-accounts`. Create the service account, assign its permissions, then choose New credential and select API key. Goodbase shows the key once.

From the CLI, sign in as a person first:

```sh
goodbase login --url https://app.example.com --account acme
goodbase service-accounts create --body '{"name":"Export","purpose":"Nightly export"}'
goodbase service-accounts permissions <id> --body '{"permissions":["files:view"],"lock_version":1,"reason":"Reads files"}'
goodbase service-accounts credential create <id> --body '{"name":"CI","scopes":["api:read"],"expires_at":"2027-06-30T00:00:00Z"}'
```

From Elixir, pass an account-loaded scope for a signed-in member:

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
| `service_accounts:view` | List and read service accounts and their credentials. |
| `service_accounts:manage` | Create, edit, suspend, and revoke service accounts, and create and revoke API keys and OAuth clients. |
| `service_accounts:delegate` | Combined with `service_accounts:manage`, change a service account's permissions and resume a suspended service account. |

Only Owner holds these permissions by default. The manager must be a live member of the account. Goodbase refuses impersonating sessions, admin API keys, service accounts, and internal executions, so a service account cannot create another service account or mint a credential.

To assign a permission, resume a service account, or create a credential for it, the manager must hold every permission the service account ends up with. Anyone with `service_accounts:manage` can suspend or revoke a service account regardless of which permissions it holds.

## The two permission lists

A service account never holds more than its account allows, and each installation configures which permissions service accounts may use at all. Goodbase keeps two separate lists because running inside Goodbase and calling from outside carry different risks.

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
| May contain | Product permissions, `files:view`, `support:paid_reply`, `search:paid_embed` | Product permissions, `files:view`, `files:upload`, `files:delete`, `files:manage`, `webhooks:view`, `webhooks:manage`, `crm:view`, `crm:edit`, `crm:delete`, `crm:export`, `webrtc:join`, `webrtc:manage` |

Product permissions are the ones your app adds under `features:` in `config :goodbase, GoodBase.Authorization`. Permissions of an optional app apply only once they exist in the permission catalog. Most optional apps register theirs when installed, while Webhooks needs a [config line](../features/webhooks.md#turning-it-on). Neither list accepts wildcards.

Configuring either list replaces its default, so repeat any default permissions you want to keep. An unknown or ineligible permission name stops the app at boot. `external_permissions` refuses every name starting with `account:`, `members:`, `roles:`, `service_accounts:`, `spending:`, `plugins:`, `runtime:`, or `agent:`.

A manager can assign any permission present in either list. Effective permissions are the intersection of three sets: the assigned permissions, the permissions the account allows, and the configured list for that mode of use. Both effective lists stay empty while the service account is suspended or revoked.

A service account with `webhooks:manage` can read and rotate the signing secrets of outbound webhook endpoints. If one of its credentials leaks, revoke the credential and rotate those signing secrets too.

## API keys

An API key requires a name, one or more scopes, and an expiry date. Available scopes are `api:read`, `api:write`, `mcp:read`, `mcp:write`, and any scopes your app registers for the `:service_credential` target. Write scope does not include read scope. Goodbase stores a SHA-256 hash of the key and never displays it again.

Every request passes three live checks. The key must hold the scope the route or tool requires, the route or tool must accept service accounts, and the service account must hold the required permission in `external_effective_permissions`. For the MCP endpoint, the account's allowed permissions must also include `mcp:connect`, though the service account does not need that permission itself. Without `mcp:connect` in the account's allowed list, the endpoint returns 404, just as it does for people. See [JSON API](../clients/json-api.md) and [OAuth and MCP](../mcp/overview.md).

An API key works only in its own account. Do not send `X-Goodbase-Account` with one, because the API returns 400.

Keys start with `sk_sa_`. Set your own prefix with:

```elixir
config :goodbase, GoodBase.ServiceAccounts.Credential, api_key_prefix: "acme_sa_"
```

A prefix contains letters, digits, and underscores, ends in an underscore, and must not overlap any other credential prefix. Changing the prefix stops Goodbase from recognizing existing keys.

`Credentials.list_credentials/3` lists credentials without their secrets. `Credentials.revoke_credential/3` revokes a credential right away and is safe to repeat. To replace a key, create the new one, move the client over, and then revoke the old one.

## OAuth clients

An OAuth client is the other kind of service account credential. Software keeps a client ID and secret and exchanges them for an access token that lasts 15 minutes by default, sending only the token to the API. Use an OAuth client when you want the long-lived secret sent only to the token endpoint, or when your HTTP library already supports the OAuth `client_credentials` grant. Otherwise, an API key is simpler.

### Create one

In the dashboard, open the service account at `/dashboard/accounts/<slug>/service-accounts`, choose New credential, and select OAuth client. Copy the client ID and client secret. Goodbase shows the secret once alongside a `curl` command for each endpoint the client can request a token for. The dashboard offers this type only while `GoodBase.Oauth` is enabled.

Over the JSON API, send a person's OAuth access token that holds both `api:read` and `api:write`:

```sh
curl https://app.example.com/api/v1/service-accounts/$SERVICE_ACCOUNT_ID/credentials \
  -H "Authorization: Bearer $PERSON_TOKEN" \
  -H "X-Goodbase-Account: acme" \
  -H "Content-Type: application/json" \
  -d '{"kind":"oauth_client","name":"CI","scopes":["api:read"],"expires_at":"2027-06-30T00:00:00Z"}'
```

The response returns `client_id` and `client_secret` in `data`, and you cannot read the secret again. `expires_at` is optional for OAuth clients; without it, the client stays active until revoked. From the CLI, pass the same JSON body to `goodbase service-accounts credential create <id> --body`.

From Elixir, `Credentials.create_oauth_client/3` takes the same arguments as `create_api_key/3` and returns `{:ok, credential, secret}`. Read the client ID from `credential.oauth_client_id`.

Client secrets start with `gbsa_sec_`. Change that prefix with `oauth_secret_prefix:` alongside `api_key_prefix:`. Goodbase stores a SHA-256 hash of the secret.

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

You can also pass `client_id` and `client_secret` in the form body instead of Basic auth. Separate multiple scopes with spaces. `scope` is required and may name only scopes that the client holds.

`resource` is required and specifies where the token works:

| `resource` | Scopes | Works at |
| --- | --- | --- |
| `<issuer>/api/v1` | `api:read`, `api:write` | The JSON API and optional apps such as PgRest |
| `<issuer>/accounts/<slug>/mcp` | `mcp:read`, `mcp:write` | The MCP endpoint of the service account's own account |

The issuer is the server's public URL published at `/.well-known/oauth-authorization-server`. A token bound to one resource does not work at the other. For MCP, you can post to `/accounts/<slug>/oauth/token` instead, which fills in `resource` for you.

Send the token as `Authorization: Bearer <token>` and omit `X-Goodbase-Account`, just as with an API key. Every request runs the three checks listed under [API keys](#api-keys). WHIP and WHEP endpoints accept API keys only.

### Lifetime

An access token lasts 900 seconds by default ([configurable](../mcp/overview.md#token-lifetimes)), or until its client expires if that is sooner. Use `expires_in` from the response. There is no refresh token, so request a fresh token the same way when one expires. Reuse each token until expiry because Goodbase [rate-limits](#limits) token requests. If the API returns 401 before the token should have expired, request a new token once. If that also fails, the client was stopped.

The [CLI](../../clients/cli/README.md#oauth-clients) handles token fetching and caching with `--client-id` and `--client-secret`.

### Rotate and revoke

You cannot change a client's secret. To rotate it, create a second client with the same scopes, move your software to the new client, and then revoke the first one. Both clients work during the transition.

`Credentials.revoke_credential/3`, `DELETE /api/v1/service-accounts/{id}/credentials/{credential_id}`, and the dashboard revoke a client permanently, and its active tokens stop working right away.

To end a single token early, such as when a job finishes, the client can revoke its own token:

```sh
curl https://app.example.com/oauth/revoke \
  -u "$CLIENT_ID:$CLIENT_SECRET" -d "token=$ACCESS_TOKEN"
```

The endpoint returns an empty 200, including for a token that is unknown or belongs to another client, leaving those other tokens untouched.

### Errors

The token endpoint returns errors as `{"error": "...", "error_description": "..."}`:

| Status | `error` | Meaning |
| --- | --- | --- |
| 400 | `invalid_request` | The client ID is missing or is not a UUID. |
| 400 | `invalid_scope` | `scope` is missing, names a scope the resource does not offer, or names a scope the client does not hold. |
| 400 | `invalid_target` | `resource` is missing, unknown, belongs to another account, or names an MCP endpoint while MCP is off for the installation or the account. |
| 401 | `invalid_client` | Unknown client or wrong secret, or the client, service account, or account is expired, suspended, or revoked. |
| 429 | `rate_limited` | Wait the number of seconds in the `retry-after` header. |
| 503 | `temporarily_unavailable` | Retry the request. |

### Limits

Active API keys and OAuth clients count together toward `max_credentials_per_service`, which defaults to 25.

Goodbase counts token requests per minute under two rate limits that superadmins can adjust at `/admin/settings`. `:oauth_token` allows 60 requests per IP address across the token, revoke, and introspect endpoints combined. `:oauth_token_client` allows 30 requests per client ID from one IP address before secret verification, and 30 requests for the client across all IP addresses after secret verification. That split keeps someone who knows only the client ID from exhausting the client's own quota.

## Changing permissions affects live credentials

A credential holds no permissions of its own. When you add a permission to a service account, every live API key and OAuth token for that service account can use it on the next request. The dashboard warns you before you save, and the event and audit record list the added names in `widened_permissions` whenever a live credential exists. If only one client should receive the new permission, create a separate service account for it.

## Suspend, resume and revoke

| Change | API keys | OAuth clients | Internal executions |
| --- | --- | --- | --- |
| Suspend the service account | Refused with 401 until resume | Active tokens stop permanently, and new tokens are refused until resume | Existing grants stop permanently |
| Suspend the account | Refused with 401 until the account becomes active again | Active tokens stop permanently, and new tokens are refused until the account becomes active again | Existing grants stop permanently |
| Replace permissions | Use the new permission set on the next request | Active tokens use the new permission set on the next request | Existing grants stop permanently |
| Revoke a key or client | That key stops permanently | That client and its tokens stop permanently | Not affected |
| Revoke the service account | All keys are revoked permanently | All clients and their tokens are revoked permanently | Existing grants stop permanently |

Suspending pauses credentials so the same API key or OAuth client ID and secret work again after resume. Internal execution grants bind to the service account's generation number. Permission changes, suspensions, resumes, and account suspension increment that generation, so any previously bound job needs a fresh grant. Suspending the account also increments the generation of service accounts that were already suspended.

Resuming checks the retained permissions again. If any assigned permission is no longer in either allowlist, `resume/3` returns `{:error, {:permissions_not_offered, names}}`. It returns `{:error, :unauthorized}` if the caller lacks `service_accounts:delegate` or does not hold every assigned permission, including a permission the account no longer allows. Replace the permissions first, then resume.

A revoked service account keeps its ID and event history, and you cannot reactivate it.

## Elixir functions

Call these functions on `GoodBase.ServiceAccounts` with an account-loaded member scope outside a database transaction. Inside a transaction, mutations return `{:error, :nested_transaction}`.

| Call | Notes |
| --- | --- |
| `list(scope, limit: 25, after: cursor)` | Returns `{:ok, %{entries: services, next_cursor: id_or_nil}}` in ID order, including revoked service accounts. `limit` accepts 1 to 100. |
| `fetch(scope, id)` | Returns `{:ok, service}` with sorted `assigned_permissions`, `effective_permissions`, and `external_effective_permissions`. |
| `create(scope, %{name: name, purpose: purpose})` | Creates an active service account with no permissions. Accepts atom keys only. Trims `name` and enforces case-insensitive uniqueness among non-revoked service accounts. |
| `update(scope, id, attrs, opts)` | Accepts `:name`, `:purpose`, and `:daily_usd_cents`. Changing the spending cap also requires `spending:manage`. Set `0` to block paid calls or `nil` to remove the cap. |
| `replace_permissions(scope, id, names, opts)` | Replaces the full permission set. Passing an unchanged set changes nothing. |
| `suspend/3`, `resume/3`, `revoke/3` | Take `scope`, `id`, and `opts`. |

`opts` must be `[lock_version: service.lock_version, reason: "Quarterly review"]` with those exact two keys. `reason` must be 1 to 200 characters, and Goodbase stores it in the event log, so keep secrets out of it. Repeating a completed suspend or revoke with the same version and reason returns the current record.

Errors return `{:error, changeset}` or one of `:unauthorized`, `:not_found`, `:stale`, `:invalid_transition`, `:invalid_fields`, `:invalid_options`, and `:nested_transaction`. `resume/3` can also return `{:permissions_not_offered, names}`. `Credentials.create_api_key/3` and `Credentials.create_oauth_client/3` can also return `:service_account_inactive` and `:credential_limit`.

## JSON API

A person manages service accounts under `/api/v1/service-accounts` with their own OAuth token and `X-Goodbase-Account: <slug>`. Reads require `api:read`, and mutations require `api:write`. Service accounts receive 403.

| Route | Body |
| --- | --- |
| `GET /service-accounts` | Query parameters: `limit`, `after`. The response includes `next_after`. |
| `POST /service-accounts` | `name`, `purpose` |
| `GET /service-accounts/{id}` | None |
| `PATCH /service-accounts/{id}` | `name`, `purpose`, or `daily_usd_cents`, plus `lock_version` and `reason` |
| `PUT /service-accounts/{id}/permissions` | `permissions`, `lock_version`, `reason` |
| `POST /service-accounts/{id}/suspend`, `/resume`, `/revoke` | `lock_version`, `reason` |
| `GET /service-accounts/{id}/credentials` | None |
| `POST /service-accounts/{id}/credentials` (API key) | `name`, `scopes`, `expires_at`. The response returns the key in `data.token`. |
| `POST /service-accounts/{id}/credentials` ([OAuth client](#oauth-clients)) | `kind: "oauth_client"` (default is `"api_key"`), `name`, `scopes`, and optionally `expires_at`. The response returns `data.client_id` and `data.client_secret`. |
| `DELETE /service-accounts/{id}/credentials/{credential_id}` | None |

A person can grant a credential only scopes covered by their own token. `api:read` covers `mcp:read`, and `api:write` covers `mcp:write`. Goodbase returns 409 for a stale `lock_version`, an inactive service account, a full credential list, or an OAuth client request while `GoodBase.Oauth` is off. An unknown `kind` returns 422.

## Letting service accounts use your app

1. Add the permission to `external_permissions` for API keys and OAuth clients, `safe_permissions` for internal executions, or both.
2. Any API route, MCP tool, or PgRest resource that declares a `permission:` accepts service accounts by default. Add `service_account: false` to restrict it to people. When `permission: nil`, Goodbase refuses service accounts unless you add `service_account: true`.
3. Verify that the handler code does not depend on `scope.user`, which is `nil` for a service account. Call `GoodBase.Accounts.Scope.principal/1` to identify who is acting.
4. If your app attaches data to scopes through a loader, register a loader for service accounts too, because Goodbase does not run `:api` and `:mcp` loaders for them:

   ```elixir
   config :goodbase, GoodBase.ServiceAccounts, loaders: [MyApp.ServiceScopeLoader]
   ```

   The module implements `load_scope(scope, :service_account)`. Goodbase keeps only the changes made to `scope.assigns`.

Service accounts cannot open the API socket, so they cannot use [change subscriptions](../features/realtime.md) or other Phoenix channels. Goodbase refuses paid operations authenticated by an API key or OAuth token, while internal executions can spend within [spending limits](../features/spending.md).

## Events and audit

Every change inserts a row into `service_account_events` and calls `GoodBase.Audit.log/4` in the same transaction. If either fails, Goodbase rolls back the change. Audit actions are `service_account.created`, `service_account.updated`, `service_account.permissions`, `service_account.suspended`, `service_account.resumed`, `service_account.revoked`, `service_account_credential.created`, and `service_account_credential.revoked`. Goodbase records actions taken by a service account with the actor `service:<id>`. Deleting the account deletes its service account events.

## Trusted execution

[Authorization.Execution](../../app/apps/goodbase/lib/goodbase/authorization/execution.ex) defines the behaviour for code that runs internal work as a service account or as a member. Register resolvers under a key:

```elixir
config :goodbase, GoodBase.ServiceAccounts,
  resolvers: [my_jobs: MyApp.JobResolver]
```

Startup validation verifies that all callbacks exist and that the configured permission lists are valid.

Call `Authorization.load_execution_scope(account_id, principal, {resolver_key, opaque_ref})` to load a scope. The resolver must validate the stored execution, grant, target, and run, and its `resolve_execution/1` callback returns `{:ok, grant}` or an error. `grant` is a map with atom keys:

- `account_id` and `principal`, where `principal` is `{:service_account, uuid, generation}` or `{:membership, membership_uuid}`. A membership grant also requires `user_id`.
- `grant_id` as a nonempty string, a positive integer `generation`, a nonblank `purpose`, a nonempty `ceiling` list of catalog permissions, and a `constraints` map.
- Optional `expires_at` as a UTC `DateTime`, optional `status` equal to `:active`, and optional `required_loaders` as a list of registered service loader modules.

Every authorization check reloads the grant and the live principal. The resolver must return `:ok` from `authorize_resource(scope, permission, resource, constraints)`, including when `resource` is `nil`, and must verify that the grant covers that resource. Core authorization also verifies the account ID when the resource carries one and evaluates configured policies. A missing grant, an expired grant, or an undecided policy results in refusal. A resolver may return `{:error, :unavailable}` for a transient failure worth retrying.

Use `Authorization.permission_transaction/3` or `/4` for protected writes. Successful writes under an execution scope append a row to `execution_events` and log an audit entry in the same transaction. Use opaque, non-secret execution and grant IDs. Goodbase omits names, purpose text, resources, and constraints from execution events.

Recheck authority right before calling an external system. A revocation after that check can still race the outbound call, so your code must record and reconcile work in flight.
