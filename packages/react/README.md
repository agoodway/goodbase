# @agoodway/goodbase-react

Create a TanStack Query client with `createGoodBaseQueryClient(options)`.
Caller options merge with GoodBase query defaults. Mount `QueryClientProvider`
and `AuthProvider` with the same client. AuthProvider configures the shared SDK
and accepts `clientConfig`, `oauthOptions`, and a `navigate(url)` callback for sign-in.

```tsx
<QueryClientProvider client={queryClient}>
  <AuthProvider store={store} config={config} queryClient={queryClient}>
    <RealtimeProvider enabled={realtime} socketOptions={socketOptions}>
      <AccountProvider accountSlug={slug} onSwitchAccount={navigateToAccount}>
        <Can permission="files:read" scope="api:read" fallback="Access required">
          <Files />
        </Can>
      </AccountProvider>
    </RealtimeProvider>
  </AuthProvider>
</QueryClientProvider>
```

`AuthProvider` retries a temporary refresh failure when the window regains
focus or the browser comes online. While restoring a session on startup, it
also retries after delays of 1, 2, and 4 seconds. If `state.refreshRetryable`
is true, offer a retry button that calls `store.hydrate()`. An existing
session stays authenticated during the interruption.

After recovery with the same identity and scopes, `AuthProvider` refetches
active SDK queries whose 401 triggered a temporary refresh failure. It does not replay mutations,
including `useRetrieval` and `useSimilar`. A 401 on an access-only session
calls `onAuthExpired`. A late 401 after logout does not.

`useMe()` uses the generated SDK key for the active slug to discover the user
and account IDs. It then reads the profile from the account-scoped query.
Invalidate either `goodBaseWebApiV1MeControllerShowQueryKey({ headers: accountHeaders(slug) })`
or `goodbase.goodBaseWebApiV1MeControllerShow.resourceKey(scope)` to refresh
the profile and permissions. Without a slug it uses `["goodbase", "me"]`.

`useAccount().scope` provides the IDs and slug for account-scoped queries.
`useAccount()` also exposes the account, slug, permissions, API scopes,
loading state, and `switchAccount(slug)`. The role is
`owner` or `member` based on the API's owner flag. With a service account key,
the scope and role are null: there is no user to key the queries by. Omit `onSwitchAccount`
for local switching. `usePermission`, `useHasScope`, and `Can` accept a
string or array and default to requiring all entries. Set `mode` to `"any"`
to accept one entry per group. Enforce authorization on the server too.

`useChannel(topic, handlers, options)` updates handlers without rejoining.
After `status` becomes `"joined"`, await `push<T>(event, payload, timeoutMs)`
for the reply. Join failures populate `error`. Use a null topic to unsubscribe.
To invalidate multiple queries on a broadcast, map the event to a list of keys.

```tsx
useChannelInvalidation(topic, {
  changed: [["tasks", slug], ["counts", slug]],
})
```

`useRealtimeInvalidation({ accountId, accountSlug, resource, queryKeys })`
refetches the queries under `queryKeys` when the server announces a change to
`resource`. It needs a user signed in through OAuth with the `api:read` scope.
API keys cannot open a socket, so with one `RealtimeProvider` stays
disconnected and the hook stays `idle`.
