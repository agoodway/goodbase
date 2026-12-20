# Register the WXT extension with Goodbase

The popup enables sign-in when it has a server URL and an OAuth client ID for the current browser. Register a separate public client for each browser using the authorization code flow with PKCE (S256). Never bundle a client secret in the extension.

## Get the callback for each build

The browser extension ID determines the callback host. The Goodbase OAuth client ID is a separate UUID. Give development and release builds their own stable browser IDs and OAuth UUIDs. Don't reuse the web SPA or MCP client.

- For unpacked Chromium builds, set `WXT_CHROME_PUBLIC_KEY` to the development public key in the format Chrome expects for the manifest's [`key`](https://developer.chrome.com/docs/extensions/reference/manifest/key) field. Otherwise the ID can change when you move the build directory. For release, use the ID assigned to your store listing. Keep private signing keys out of the project.
- For Firefox, set `WXT_FIREFOX_ID` to a stable Gecko ID, such as `my-product-dev@example.org`. Use a separate release ID for signing. Set `WXT_FIREFOX_OAUTH_CLIENT_ID` to a new UUID and `WXT_GOODBASE_URL` to the issuer. [Build and load the add-on](https://github.com/agoodway/goodbase-extension), then copy the result of `browser.identity.getRedirectURL()` from its console. Firefox derives the HTTPS callback from the Gecko ID. The temporary `moz-extension:` address is unrelated.

The first unconfigured Chrome build has no `identity` permission. Copy **Extension ID** from the popup and use `https://<extension-id>.chromiumapp.org/` with the trailing slash. Without a public key, WXT's development and production output directories produce different IDs.

Check each build separately. Never use a wildcard, an extension origin or the web SPA's `/auth/callback`.

## Configure Goodbase and WXT

Add the extension to `spa_clients` in your own `app/config/user_app.dev.exs`. Replace both example values with your development UUID and callback. Keep any other configured clients in the list, since a new list replaces the previous one.

```elixir
import Config

config :goodbase, GoodBase.Oauth,
  spa_clients: [
    %{
      id: "33333333-3333-4333-8333-333333333333",
      name: "Browser extension (dev)",
      redirect_uris: ["https://abcdefghijklmnopabcdefghijklmnop.chromiumapp.org/"],
      skip_consent: false
    }
  ]
```

For Firefox, use the Firefox UUID and callback in their own `spa_clients` entry. For release, use `app/config/user_app.prod.exs` with a different UUID, a release name and only the release callback. Leave the upstream defaults and dynamic registration policy unchanged.

Set the matching public values for the WXT build in the extension checkout’s `.env.production` (or `.env.development` for Chrome live reload). Omit the browser settings you don't use:

```dotenv
WXT_GOODBASE_URL=http://localhost:4000
WXT_OAUTH_CLIENT_ID=33333333-3333-4333-8333-333333333333
WXT_FIREFOX_ID=my-product-dev@example.org
WXT_FIREFOX_OAUTH_CLIENT_ID=44444444-4444-4444-8444-444444444444
```

Use the issuer exactly as Goodbase publishes it, without `/api/v1`. For a local worktree, check the port with `bash app/scripts/dev_port.sh`. For release, use the public HTTPS issuer and the release UUID. Rebuild after changing WXT variables.

For Chrome, rebuild with `WXT_GOODBASE_URL` and `WXT_OAUTH_CLIENT_ID` set, then click **Reload** on `chrome://extensions`. Open the extension's service worker console and run `chrome.identity.getRedirectURL()`. Confirm it matches the callback in `spa_clients` exactly, including the trailing slash.

The extension requests only `scope=api:read` for `resource=<issuer>/api/v1`. The SPA registration itself doesn't limit scopes to read-only. The worker uses the same `redirect_uri` for authorization and code exchange and verifies `iss` against `WXT_GOODBASE_URL`.

## Provision and check

With OAuth enabled and the development database migrated, run this from `app/`. It provisions the configured clients and scopes without running user seeds. Replace the UUID with the one you configured.

```sh
mix run -e '
  :ok = GoodBase.Oauth.Provisioning.provision()
  client = GoodBase.Repo.get!(Boruta.Ecto.Client, "33333333-3333-4333-8333-333333333333")
  IO.inspect(Map.take(client, [:id, :confidential, :pkce, :redirect_uris]))
'
```

Expect `confidential: false`, `pkce: true` and exactly the callback you copied. Rerunning with the same configuration keeps the same client. Adding a redirect to an existing SPA client revokes its previous consent. In a release, `GoodBase.Release.migrate()` already provisions OAuth after migrations.

With Phoenix running, check discovery using the same URL as the build:

```sh
issuer=http://localhost:4000
curl -fsS "$issuer/.well-known/oauth-authorization-server"
curl -fsS "$issuer/.well-known/oauth-protected-resource/api/v1"
```

Check that `issuer` matches `WXT_GOODBASE_URL`, `resource` is that issuer plus `/api/v1` and `scopes_supported` includes `api:read`.

To check provisioning independently of your development data, run the regression from `app/` with a fresh test database name:

```sh
BRANCH_DB=wxt_$$ mix test apps/goodbase/test/goodbase/oauth/extension_provisioning_test.exs
```

The extension test provisions twice, finds one client for the callback and checks that Goodbase rejects a different extension ID or path. It does not exercise browser sign-in.

## Test sign-in in Chrome

Use a disposable, seeded Phoenix instance on `localhost` or `127.0.0.1`. Register the callback for `.output/chrome-mv3` with consent required. Use a client for which `user@example.com` hasn't already granted access. Export `GOODBASE_TEST_PASSWORD` with the seed user's password in your shell, outside the WXT configuration. From the extension checkout, substitute the local issuer and client UUID:

```sh
WXT_GOODBASE_URL=http://localhost:4000 \
WXT_OAUTH_CLIENT_ID=33333333-3333-4333-8333-333333333333 \
GOODBASE_TEST_LOGIN=1 just test-chrome
```

The test closes the popup during sign-in, cancels the Chrome window, denies consent, then grants it. It checks the HTML return page and both seeded profiles (Acme Corp and Globex Industries). It delays one profile response while switching accounts, stops the worker, interrupts the next token request and retries. The worker must restore the last confirmed account by ID. Signing out must clear session storage.

Goodbase remembers consent after sign-out. Disconnect the client in the user's settings or start with fresh data before repeating the test.

## Test sign-in in Firefox

Use the same disposable seed data and `GOODBASE_TEST_PASSWORD` as in the Chrome test. Register the Firefox callback with consent required. Run from the extension checkout with your own Firefox settings. The test only accepts a local HTTP issuer so it can delay a profile response and interrupt a refresh in the test profile.

```sh
WXT_GOODBASE_URL=http://localhost:4000 \
WXT_FIREFOX_ID=my-product-dev@example.org \
WXT_FIREFOX_OAUTH_CLIENT_ID=44444444-4444-4444-8444-444444444444 \
GOODBASE_TEST_LOGIN=1 just test-firefox
```

The test checks the same sign-in and account scenarios as Chrome. It waits for Firefox to suspend its event page before reopening the popup. Disconnect the client or reset the disposable data before repeating the consent test.
