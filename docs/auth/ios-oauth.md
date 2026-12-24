# OAuth for the GoodBase iOS starter

The iOS app has its own public OAuth client. It uses the system browser, the authorization code flow, and S256 PKCE, so it never needs a client secret.

## Development

`just setup` provisions the starter clients. On an existing, migrated database, run this command from `app/` to provision OAuth without running user seeds:

```sh
mix run -e ':ok = GoodBase.Oauth.Provisioning.provision()'
```

Restart Phoenix after any configuration change. Set the app's server URL to the `issuer` value from `/.well-known/oauth-authorization-server`. The scheme, host, and port must match exactly. On a physical device, use a reachable HTTPS host and set `PHX_HOST` to that hostname in development, because the device's loopback address points to the device itself.

| Setting | Development value |
| --- | --- |
| Client ID | `44444444-4444-4444-8444-444444444444` |
| iOS URL scheme | `org.goodbase.starter` |
| Redirect URI | `org.goodbase.starter:/oauth/callback` |
| Resource | `<issuer>/api/v1` |
| Scope | `api:read api:write` |

Use one slash after the colon. This private-use URI has no host ([RFC 8252 §7.1](https://www.rfc-editor.org/rfc/rfc8252#section-7.1)). Do not add the scheme to CORS, dynamic client registration, or the SPA's redirects.

## Sign in, refresh and sign out

Send all POST requests as `application/x-www-form-urlencoded`.

1. Open `GET /oauth/authorize` with `response_type=code`, `client_id`, `redirect_uri`, `resource`, `scope`, a fresh random `state`, `code_challenge_method=S256`, and `code_challenge` (the unpadded base64url encoding of the SHA-256 digest of the verifier). Keep the verifier in the app.
2. After sign-in and consent, verify the exact callback scheme and path, the absence of a host, `state`, and `iss`. A denial returns `error=access_denied` instead of a code.
3. POST `grant_type=authorization_code`, `client_id`, `code`, `code_verifier`, the same `redirect_uri`, and `resource` to `/oauth/token`. Send the returned access token as `Authorization: Bearer <token>` to `/api/v1`.
4. To refresh, POST `grant_type=refresh_token`, `client_id`, `resource`, and the current `refresh_token` to `/oauth/token`. Serialize refreshes and replace both tokens together, because Goodbase rejects the old refresh token.
5. To sign out, POST `client_id` and `token` (the current refresh token) to `/oauth/revoke`, then clear both tokens locally.

## Production registration

The starter registration exists only in development and tests when `provision_local_client` is enabled. In production, choose your own stable UUID and a reverse-domain scheme based on a domain you control. Add the registration to `app/config/user_app.prod.exs` and configure the same values in the app:

```elixir
import Config

config :goodbase, GoodBase.Oauth,
  native_clients: [
    %{
      id: "f57f4997-af57-4966-a1b7-86b625894a51",
      name: "Example Mobile",
      redirect_uris: ["com.example.mobile:/oauth/callback"]
    }
  ]
```

`GoodBase.Release.migrate/0` provisions these clients. Each registration accepts one exact callback, with no query, fragment, or wildcard. Goodbase checks the configured ID and callback against the stored registration before redirecting. Provisioning refuses to overwrite a conflicting client, so use a new UUID for a different registration. Native clients can request only `api:read` and `api:write` for `/api/v1`, even when MCP is enabled.
