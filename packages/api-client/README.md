# @agoodway/goodbase-api-client

Use `configureGoodBaseClient(config)` to configure the shared `client` used by
the generated SDK. For SSR and multi-tenant workers, create one isolated client
per request and pass it to each SDK call.

```ts
const client = createGoodBaseClient({
  baseUrl,
  getAccessToken: () => store.getAccessToken(),
  refreshAccessToken: () => store.refreshAccessToken(),
  getAccountSlug: () => slug,
  userScopedPaths: ["/api/v1/profile", "/api/v1/admin/*", /^\/api\/v1\/public\//],
  headers: () => ({ "X-Request-Id": requestId }),
  credentials: "omit",
  requestInterceptors: [request => request],
  responseInterceptors: [response => response],
})
await goodBaseWebApiV1MeControllerShow({ client })
```

Strings ending in `/` or `*` match prefixes. Other strings match exactly.
Explicit headers take precedence over defaults. Interceptors run in order on
each attempt and can return promises.

## Errors

SDK calls resolve to `{ data, error, request, response }`. Check `error` before
using `data`. A server error is an `ApiError` with a `status`. When the request
never reached the server or was cancelled, `error` is the original error, such as
a `TypeError` or `AbortError`, and `response` is undefined. Pass
`throwOnError: true` to throw the error instead.

## Sessions

Construct `new AuthStore({ config, storage, keyPrefix, refreshSkewMs })`.
Storage defaults to browser session storage. Supply a synchronous or asynchronous
adapter with `getItem`, `setItem`, and `removeItem`, or use `null` for memory only.
Await `hydrate()` to restore a session from a persisted refresh token.
Use `await store.setTokens(oauthResponse)` for a non-PKCE login, or
`await store.setApiKey(key)` for a service account key (`sk_sa_...`). The key
belongs to one account, and the API refuses an account header with it.
`AuthProvider` omits the header. A client you create yourself needs
`isServiceAccountKey: () => store.isServiceAccountKey()`. Use
`setApiKey(key, "admin")` for an admin key (`sk_adm_...`), which can name an
account when it was created with cross-account access. API keys and OAuth access
tokens are never written to storage. Passing a null key clears the session.

If a refresh fails temporarily, `hydrate()` returns `refreshRetryable: true`
and keeps the stored refresh token. A cold session stays `loading`. Call
`hydrate()` again to retry. In React, [`AuthProvider`](../react/README.md)
retries on startup, reconnect, and focus. Direct `refreshAccessToken()` calls throw
`ApiError` on temporary failures and return `null` for missing or rejected
credentials. During a temporary failure the API client returns the original
401 without replaying the request or calling `onAuthExpired`. The SDK sets
`ApiError.refreshRetryable` on that response, even if the session recovers
before the response body arrives.

Set `config.resource` to customize the OAuth resource across reloads, or to
`null` to omit it. `startLogin(returnTo, { resource, extraParams })` can
override the resource for one login. Extra parameters cannot overwrite PKCE
or other required parameters.

Proactive refresh is opt-in. `refreshSkewMs` requests rotation before expiry,
capped at half the token lifetime. `onTokenRefreshed(tokens)` and
`onLogout(reason)` observe changes. With `crossTabSync: true`, browsers
supporting BroadcastChannel receive logout and login signals. Login restoration
in another tab requires a shared storage adapter. Signals contain no credentials.
With a shared adapter and Web Locks, tabs take turns refreshing the session.
Without Web Locks, only requests within the same store share a refresh.
Call `dispose()` to release timers and the channel.

## Realtime and formatting

Only a user's OAuth access token can open a socket. The API refuses a socket
token to service account and admin keys.

`createGoodBaseSocket` accepts `socketPath`, `params`, `transport`, `logger`,
`heartbeatIntervalMs`, and `reconnectAfterMs`. Provide `refreshAccessToken`
to rotate credentials after an auth rejection. If the server rejects the
credentials, the socket enters `auth_error` and calls `onAuthError`. Call
`connect()` after signing in again. A temporary SDK refresh failure leaves
the socket in `error`. `RealtimeProvider` reconnects when the session recovers.

`formatDate`, `formatTime`, and `formatDateTime` use UTC by default and accept
`{ timeZone, locale }`. `formatRelativeTime` localizes elapsed time.
