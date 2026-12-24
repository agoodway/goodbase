# Notifications and push delivery

## Notifications

Notifications tell a member about something that happened in an account.
GoodBase delivers each notification on two default channels, in the app (through
the bell in the dashboard header and the Notifications page) and by email. Every
kind has a default for each channel, and each member can change those defaults
per account at `/dashboard/accounts/<slug>/settings/notifications`. Every
notification email links to that page and carries a one-click unsubscribe link
for its kind.

* In-app delivery is on or off.
* Email delivery is immediately, digest, or off.

A digest is one email per account that lists the notifications routed to it
since the previous digest. Members set their schedule on the same settings page,
through `/api/v1/me/notification-digest`, or with `notification-digest` in the
CLI. They can choose daily, weekdays, or weekly delivery at any quarter-hour
time in their own time zone. The default schedule is weekdays at 07:00 in the
member's effective time zone (`Etc/UTC` when unset), and it starts with a
member's first digest notification. A digest's unsubscribe link turns the digest
off.

Two PgFlow jobs send digests. `DigestJob` runs every minute to queue due
digests, and `SendDigestJob` sends each one. `DigestJob` runs on its
[recurring schedule](../operations/workloads.md#recurring-schedules), which is
off in development unless `pg_cron` runs it. Local times use
the `tz` time zone database (`config :elixir, :time_zone_database,
Tz.TimeZoneDatabase`).

Upstream sends three member kinds, `members:added` (to the person added),
`members:joined` (to members who hold `members:invite`), and
`members:roles_changed` (to the member whose roles changed). GoodBase keeps
notifications for 90 days by default (`retention_days`).

### Adding notifications in your app

A source module declares the kinds for one area of your product and renders
them. It implements `GoodBase.Notifications.Source`. Every kind name starts
with the source's `key()` and a colon. When `permission` is set, a member must
hold that permission to receive the kind, and the settings page shows the kind
locked to anyone without it.

```elixir
defmodule MyApp.Billing.Notifications do
  @behaviour GoodBase.Notifications.Source

  alias GoodBase.Notifications.Kind

  @impl true
  def key, do: "billing"

  @impl true
  def name, do: "Billing"

  @impl true
  def kinds do
    [
      %Kind{
        name: "billing:refunded",
        label: "Payment refunded",
        description: "Someone refunded a payment.",
        permission: "billing:view",
        defaults: %{in_app: :immediate, email: :immediate}
      }
    ]
  end

  @impl true
  def render(%{kind: "billing:refunded", subject_id: id, params: params}, scope) do
    %{
      title: "Invoice #{params["number"]} was refunded",
      body: nil,
      path: "/dashboard/accounts/#{scope.account.slug}/invoices/#{id}"
    }
  end
end
```

List the module under `sources:` in `config/user_app.exs`. The `Members` source
is always present and must not be listed:

```elixir
config :goodbase, GoodBase.Notifications,
  sources: [MyApp.Billing.Notifications]
```

When the `:goodbase` app starts, it validates the catalog. A duplicate kind, a
name without its source's prefix, a permission outside the permission catalog,
or an invalid default raises `ArgumentError`.

`render/2` runs every time a notification is listed or emailed, using the
reader's scope so it shows current names and can re-check access. Return
`path: nil` when the reader may no longer open the subject. `render/2` must not
raise on `params` stored by an older version of your code. If it does raise,
the reader sees the kind's label instead. Add `render_email/2` to customize the
email subject and text.

### Sending one

Call `GoodBase.Notifications.notify/4` inside the transaction of the change it
reports so the notification and its delivery commit or roll back with it:

```elixir
Authorization.permission_transaction(scope, "billing:refund", fn resolved ->
  account_id = resolved.account_user.account_id

  with {:ok, invoice} <- MyApp.Billing.refund(account_id, id) do
    # Offer it to everyone; notify/4 keeps those who hold billing:view.
    user_ids = MyApp.Billing.member_user_ids(account_id)

    {:ok, _count} =
      GoodBase.Notifications.notify(account_id, "billing:refunded", user_ids,
        subject: {"invoice", invoice.id},
        params: %{"number" => invoice.number},
        actor_user_id: scope.user.id,
        dedupe_key: "refunded:#{invoice.id}"
      )

    {:ok, invoice}
  end
end)
```

`notify/4` skips the actor, users who are not members of the account, users
without the kind's permission, and users who turned all channels off. A second
call with the same `dedupe_key` creates nothing for a user who already has one.
GoodBase stores `params` as JSON, so use string keys. Each notification records
the deliveries its recipient had chosen when it was sent.

## Apple push notifications

Push delivery stays off until you configure Apple Push Notification service
(APNs). Without configuration, the API omits `push` from notification
preferences and kind defaults. In-app notifications and email keep their
existing behavior.

### Configure the server

1. In Apple Developer, enable Push Notifications for the app ID. Add the Push
   Notifications capability to the signed iOS target. The APNs topic is the
   target's bundle ID, not its OAuth client ID or callback scheme.
2. Create an APNs authentication key for the right environment and topic. Note
   the key ID and Apple Developer team ID. Mount the downloaded `.p8` file as a
   server secret. Never commit it or put it in the app.
3. Run `mix ecto.migrate` from `app/` or use the normal release migration.
   Configure the same environment on every API and PgFlow worker node. Allow
   outbound HTTP/2 over TLS on port 443 to `api.sandbox.push.apple.com` or
   `api.push.apple.com`. Keep server clocks synchronized.

Add this to `app/config/user_app.runtime.exs`:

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
uses one topic and environment, and tokens do not work across environments.
GoodBase registers the `push` channel automatically. Do not add it to
`channels:` or configure another adapter with the same key.

To rotate the signing key, update the secret and key ID together and restart
all nodes before revoking the old key. To disable push, unset `APNS_ENABLED`
and restart. Disabling delivery preserves preferences, and registrations still
expire after seven days without a check-in.

### Register an installation

Use an [OAuth access token](../auth/ios-oauth.md) with `api:write`. Do not send
`X-Goodbase-Account`. The server refuses service account and admin API keys
with `403`, because a push device belongs to a person. Generate a random UUID
once per installation. After the user grants notification permission, send the
latest token from iOS on launch, whenever the app returns to the foreground,
and whenever the token changes:

```http
PUT /api/v1/me/push-devices/{installation_id}
Authorization: Bearer <access token>
Content-Type: application/json

{"token":"<hex-encoded APNs token>"}
```

Send the token as 16 to 512 bytes encoded as pairs of hex digits with no
separators. The server supplies the topic and environment. A successful `PUT`
returns `204` and renews the registration for seven days, even if the token has
not changed. After seven days without a check-in, delivery stops, and the next
`PUT` can claim the expired installation or token as a new registration.
Invalid input returns `422`, disabled push returns `404`, and an installation
or token still registered to another user returns `409`.

The notification sweep runs every minute and deletes up to 500 expired
registrations, oldest first, skipping registrations that are being renewed.
Delivery stops at expiry even if the sweep has a backlog.

Before signing out, switching users, or revoking OAuth access, call
`DELETE /api/v1/me/push-devices/{installation_id}`. Also unregister when the
user withdraws notification permission. `DELETE` returns `204` even if the
caller has no matching installation. OAuth revocation alone does not remove the
registration. If `DELETE` fails, the device may still receive the previous
user's alerts until the lease expires, so retry `DELETE` with that user's
credentials before handing the device to someone else. A new user who receives
`409` can retry registration after removal or expiry.

### Choose what to send

One registration covers all active memberships, while preferences apply
separately to each account. Send `X-Goodbase-Account` with the account-scoped
endpoints:

- `GET /api/v1/notification-kinds` reports `defaults.push`. Membership
  additions for the recipient (`members:added`), changes to their roles
  (`members:roles_changed`), support replies (`support:ticket_replied`), and
  disabled webhook endpoints (`webhooks:endpoint_disabled`) default to
  `immediate`. Other account kinds default to `off`. A product kind can set
  `push: :immediate` in its `defaults` map.
- `GET /api/v1/me/notification-preferences` reports the effective
  `push.delivery` and `push.source`. Send `PATCH` to the same path with
  `immediate`, `off`, or `null` to restore the default:

```json
{"entries":[{"kind":"members:roles_changed","channel":"push","delivery":"off"}]}
```

### Verify delivery

Sign in on a development device, allow notifications, and verify a `204`
registration response. With the app in the background, have another member
change the test user's roles. If no alert arrives, check both PgFlow queues.

`notification_deliver` announces inbox updates and queues push jobs for the
whole batch of up to 25 recipients before rendering any immediate email. It
looks up installations in one query, fetching up to 16 per notification plus a
check for another page. Recipients without a live installation need no push
job, and an email retry does not queue the same push again.

`notification_push` handles additional pages and sends one alert per job. Only
this queue contacts APNs. For a `403`, check the signing key, team ID, topic,
and server clock. An invalid token or a `410` retires the affected registration
unless it has since refreshed. If the installation renews during a rejected
send, PgFlow retries with its current token without resending successful alerts
to other installations.

Each send rechecks membership, permission, push opt-outs, and the registration
lease. It skips read notifications and notifications at least an hour old.
PgFlow retries transient failures independently for each installation, up to
five attempts. GoodBase uses the notification ID as the APNs collapse ID. APNs
does not queue these alerts for offline devices, so delivery is best effort.

The payload includes `aps`, `account_slug`, `account_id`, `notification_id`,
and the source's `path` or `null`. Treat the link as a navigation hint and
verify access again when opening it. A push-only notification does not require
an inbox entry. Alerts show the account name and kind label, keeping inbox
previews off the lock screen. Keep secrets out of labels and paths.
