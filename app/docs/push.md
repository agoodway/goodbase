# Apple push notifications

Push is off until you configure Apple Push Notification service (APNs). Without
configuration, the API omits `push` from notification preferences and kind
defaults. In-app notifications and email keep their existing behavior.

## Configure the server

1. In Apple Developer, enable Push Notifications for the app ID. Add the Push
   Notifications capability to the signed iOS target. The APNs topic is the
   target's bundle ID, not its OAuth client ID or callback scheme.
2. Create an APNs authentication key for the right environment and topic.
   Note the key ID and Apple Developer team ID. Mount the downloaded `.p8`
   file as a server secret. Never commit it or put it in the app.
3. Run `mix ecto.migrate` from `app/` or use the normal release migration.
   Configure the same environment on every API and PgFlow worker node.
   Allow outbound HTTP/2 over TLS on port 443 to `api.sandbox.push.apple.com`
   or `api.push.apple.com`. Keep server clocks synchronized.

Add this to your own `app/config/user_app.runtime.exs`:

```elixir
import Config

if System.get_env("APNS_ENABLED") == "true" do
  environment =
    case System.fetch_env!("APNS_ENVIRONMENT") do
      "sandbox" -> :sandbox
      "production" -> :production
    end

  config :goodbase, GoodBase.Notifications.APNs,
    environment: environment,
    topic: System.fetch_env!("APNS_TOPIC"),
    team_id: System.fetch_env!("APNS_TEAM_ID"),
    key_id: System.fetch_env!("APNS_KEY_ID"),
    private_key: File.read!(System.fetch_env!("APNS_KEY_PATH"))
end
```

Set `APNS_ENABLED=true` and restart the nodes. Use `sandbox` for development
signing and `production` for TestFlight and App Store builds. Each deployment
uses one topic and environment. Tokens do not work across environments.
GoodBase registers the `push` channel automatically. Do not add it to
`channels:` or configure another adapter with the same key.

To rotate the signing key, update the secret and key ID together and restart
all nodes before revoking the old key. To disable push, unset `APNS_ENABLED`
and restart. Disabling delivery preserves preferences. Registrations still
expire after seven days without a check-in.

## Register an installation

Use an [OAuth access token](ios-oauth.md) with `api:write`. Do not send
`X-Goodbase-Account`. Service account and admin API keys are refused with 403,
because a push device belongs to a person. Generate a random UUID once
per installation. After the user grants notification permission, send the
latest token from iOS on launch, whenever the app returns to the foreground
and whenever the token changes:

```http
PUT /api/v1/me/push-devices/{installation_id}
Authorization: Bearer <access token>
Content-Type: application/json

{"token":"<hex-encoded APNs token>"}
```

Send the token as 16 to 512 bytes encoded as pairs of hex digits, with no
separators. The server supplies the topic and environment. A successful PUT
returns `204` and renews the registration for seven days, even if the token
hasn't changed. After seven days without a check-in, delivery stops. The next
PUT can claim the expired installation or token as a new registration.
Invalid input returns `422`, disabled push returns `404`, and an installation
or token still registered to another user returns `409`.

The notification sweep runs every minute and deletes up to 500 expired
registrations, oldest first. It skips registrations that are being renewed.
Delivery stops at expiry even if the sweep has a backlog.

Before signing out, switching users or revoking OAuth access, call
`DELETE /api/v1/me/push-devices/{installation_id}`. Also unregister when
notification permission is withdrawn. DELETE returns `204` even if the caller
has no matching installation. OAuth revocation alone does not remove the
registration. If DELETE fails, the device may still receive the previous
user's alerts until the lease expires. Retry DELETE with that user's credentials
before handing the device to someone else. A new user who gets `409` can
retry registration after removal or expiry.

## Choose what to send

One registration covers all active memberships. Preferences apply separately
to each account. Use `X-Goodbase-Account` with the account-scoped endpoints:

- `GET /api/v1/notification-kinds` reports `defaults.push`. Membership additions
  for the recipient, changes to their roles, support replies and disabled
  webhook endpoints default to `immediate`. Other account kinds default to
  `off`. A product kind can set `push: :immediate` in its `defaults` map.
- `GET /api/v1/me/notification-preferences` reports the effective `push.delivery`
  and `push.source`. PATCH the same path to set `immediate`, `off` or `null`
  to restore the default. For example:

```json
{"entries":[{"kind":"members:roles_changed","channel":"push","delivery":"off"}]}
```

## Verify delivery

Sign in on a development device, allow notifications and check for a `204`
registration. With the app in the background, have another member change the
test user's roles. If no alert arrives, check both PgFlow queues.

`notification_deliver` announces inbox updates and queues push jobs for the
whole batch of up to 25 recipients before rendering any immediate email. It
looks up installations in one query, up to 16 per notification plus a check
for another page. Recipients without a live installation need no push job.
An email retry does not queue the same push again.

`notification_push` handles additional pages and sends one alert per job.
Only this queue contacts APNs. For a `403`, check the signing key, team,
topic and server clock. An invalid token or a `410` retires the affected
registration unless it has since refreshed. If the installation renews
during a rejected send, PgFlow retries with its current token. It does not
resend successful alerts to other installations.

Each send rechecks membership, permission, push opt-outs and the registration
lease. It skips read notifications and those at least an hour old. PgFlow
retries transient failures independently for each installation, up to five
attempts. GoodBase uses the notification ID as the APNs collapse ID.
APNs does not queue these alerts for offline devices. Delivery is best effort.

The payload includes `aps`, `account_slug`, `account_id`, `notification_id`
and the source's `path` or `null`. Treat the link as a navigation hint and
verify access again when opening it. A push-only notification need not have
an inbox entry. Alerts show the account name and kind label. GoodBase keeps
inbox previews out of the lock screen. Keep secrets out of labels and paths.
