# Notifications

Members are told about changes in an account through a bell in the dashboard header, a Notifications page, and email. Each member chooses, per account and per kind, whether a kind shows in the app and whether it is emailed. Every notification email links to those settings and carries a one-click unsubscribe link.

## Sub-features

- `notifications-bell` shows the unread count on the bell and the latest notifications in its panel, with `Mark all read` and `View all`.
- `notifications-inbox` lists the account's notifications, newest first, with unread ones marked, filters by status and kind, and marks one or all read.
- `notifications-settings` shows every kind grouped by source with an in-app switch and an email choice, `Default` or `Custom` markers, `Reset`, and kinds locked for members without the kind's permission.
- `notifications-email` sends an immediate email with links to the settings page and to unsubscribe.
- `notifications-unsubscribe` asks before it turns one kind's email off, and works signed out.
- `digest-schedule` shows the Email digest panel as not active, saves a schedule and shows the next send in its zone, and turns digests off.
- `digest-browser-zone` preselects the browser's time zone before a schedule is saved.
- `digest-unsubscribe` asks on GET and turns the digest off on POST, signed out.
- `digest-api` reads and changes the schedule at `/api/v1/me/notification-digest`.
- `notifications-members` sends `members:added` to an added user, `members:joined` to other members who may invite, and `members:roles_changed` to the member whose roles changed.

## How to get to it (user POV)

- Choose the bell in the dashboard header, then `View all`.
- Choose `Notifications` in the user menu.
- Open `/dashboard/accounts/<account slug>/notifications` directly.
- Choose `Settings` on the Notifications page, or open `/dashboard/accounts/<account slug>/settings/notifications` directly.
- Choose the `Stop these emails` link in a notification email, which opens `/notifications/unsubscribe/<token>`.

## Driving it with scripts/ui

Preconditions:

- Baseline state, signed in as `user@example.com` ([log in](./log-in.md)): owner of `acme-corp`, with no other members and no notifications.

- **Empty bell.** Run `$S/ui goto /dashboard/accounts/acme-corp`. `$S/ui attr 'role=button[name^="Notifications"]' aria-label` prints `Notifications` and `$S/ui count '#notification-bell-count'` prints `0`. Run `$S/ui click 'role=button[name="Notifications"]'` and `$S/ui wait '#notification-bell-empty'`; it reads `No notifications yet.` `$S/ui press Escape` closes it.
- **Invite an admin.** On `/dashboard/accounts/acme-corp/users`, add `newperson@example.com` with Admin ticked, as in [account users](./account-users.md). The owner's bell still prints `Notifications`: the person who acts is never notified.
- **Second user signs in.** Run `$S/ui reset`, request a magic link for `newperson@example.com` on `/users/log-in`, open it from `/dev/mailbox` as in [log in](./log-in.md), and choose `Confirm and log in only this time` (the invited user is unconfirmed). On `/dashboard/accounts/acme-corp` the bell label is `Notifications, 1 unread` and `$S/ui text '#notification-bell-count'` prints `1`.
- **Bell panel.** Run `$S/ui click 'role=button[name^="Notifications"]'` and `$S/ui wait '#notification-bell-items'`. The panel lists `You were added to Acme Corp` with a `Mark read` button.
- **Joined.** Still as newperson, add `third@example.com` (no roles ticked) on the Users page. Sign back in as `user@example.com`. The bell reads `Notifications, 1 unread` and `/dashboard/accounts/acme-corp/notifications` lists `third@example.com joined Acme Corp`.
- **Roles changed.** As the owner, open `Edit roles of newperson@example.com`, untick Admin and save (`Roles updated.`). Sign in as newperson. `/dashboard/accounts/acme-corp/notifications` lists `Your roles changed` with `You now hold: Member.` above `You were added to Acme Corp`, both followed by `(unread)` in the ARIA snapshot.
- **Mark one read.** Run `$S/ui click 'role=button[name="Mark read"] >> nth=1'`. The older row loses its dot and `(unread)`, and the bell label becomes `Notifications, 1 unread`.
- **Filter.** Run `$S/ui select '#notifications-filters select >> nth=0' unread`. The URL ends in `?status=eq.unread` and `$S/ui count '#notifications > *'` prints `1`.
- **Settings defaults.** Run `$S/ui goto /dashboard/accounts/acme-corp/settings/notifications`. `#notification-source-members` holds rows `#kind-members-added`, `#kind-members-roles_changed` and `#kind-members-joined`. Every `[id$="-source"]` marker reads `DEFAULT`. `#kind-members-added-email` is `off`; the other two are `digest` and show `Sent in your digest.` `#kind-members-joined` has `data-locked="true"`, a lock icon and `Your roles don't include this notification.`, and its controls are disabled.
- **Override.** Run `$S/ui select '#kind-members-roles_changed-email' off`. The flash reads `Saved.`, `$S/ui text '#kind-members-roles_changed-email-source'` prints `CUSTOM` and `#kind-members-roles_changed-reset` appears. `$S/ui click '#kind-members-added-in-app'` turns the switch off and its marker reads `CUSTOM`. Reload: both stay.
- **Email.** Run `$S/ui select '#kind-members-roles_changed-email' immediate`. Sign in as the owner and tick Admin for newperson again, which also unlocks `#kind-members-joined` for newperson. `/dev/mailbox` opens `Your roles changed`, whose text ends with the settings link and `Stop these emails:` followed by a `/notifications/unsubscribe/` link.
- **Unsubscribe.** Take the link with `LINK=$($S/ui attr 'role=link[name*="/notifications/unsubscribe/"]' href)`, run `$S/ui reset` and `$S/ui goto "$LINK"`. It prints `status 200` and the heading reads `Stop these emails?`; nothing has changed yet. Run `$S/ui click 'role=button[name="Unsubscribe"]'`. The heading reads `You're unsubscribed` with a `Notification settings` link.
- **Digest panel.** As `user@example.com`, open `/dashboard/accounts/acme-corp/settings/notifications`. `#notification-digest` shows `#digest-inactive` (`Not active yet: save to start digests.`) and no `notification_digest_schedules` row exists. Run `$S/ui select '#digest-cadence' weekly`, `$S/ui wait '#digest-weekday'`, `$S/ui select '#digest-weekday' 5`, `$S/ui select '#digest-send-time' 16:00`, `$S/ui select '#digest-time-zone' America/Chicago` and `$S/ui click '#save-digest'`. The flash reads `Digest schedule saved.` and `#digest-next-send` reads `Next digest: Friday, <Month D> at 16:00 (America/Chicago)`. The row reads `weekly|5|16:00:00|America/Chicago|t`.
- **Digest off.** `$S/ui click '#digest-enabled'` and `$S/ui click '#save-digest'`. `#digest-off` reads `Digests are off.`, digest kinds' hints read `Digests are off, so these show only in the app.`, and the row's `enabled` is `f`.
- **Digest API.** The route belongs to a person, so get an OAuth token with `api:read` and `api:write` as in [JSON API](./api.md) and send it with `X-Goodbase-Account: acme-corp`. A service account key gets 403. `GET /api/v1/me/notification-digest` answers 200 with the schedule. `PATCH` with `content-type: application/json` and `{"cadence":"daily","send_time":"08:30","time_zone":"Europe/Paris","enabled":true}` answers 200 with `next_send_at` at 08:30 Paris time in UTC. `PATCH` with `{"send_time":"07:10","time_zone":"Mars/Olympus"}` answers 422 with errors on both fields.
- **Proof.** Snapshot and screenshot the bell, the inbox, the settings page and both unsubscribe pages. Check the stored rows read-only: `select u.email, n.kind, n.in_app, n.email, n.read_at is not null from notifications n join users u on u.id = n.user_id order by n.inserted_at` and `select kind, channel, delivery from notification_preferences`. After the unsubscribe the preference for `members:roles_changed` / `email` is `off`.

## Gotchas

- The person who makes a change is never notified of it, so one user alone never sees a notification. Every journey needs a second user.
- `members:joined` goes only to members who hold `members:invite`. After newperson loses Admin, that kind is locked on newperson's settings page.
- `members:added` emails are off by default because the invite already sends `You've been added to Acme Corp`. `members:roles_changed` and `members:joined` default to `digest`. Set a kind's email to `Immediately` before expecting a notification email right away.
- Digests are sent by a per-minute job that runs on its recurring schedule. Dev turns PgFlow's scheduler off (`cron_backend: :disabled`) and the verify database has no pg_cron, so no digest email reaches `/dev/mailbox` and the digest unsubscribe page has no link to open from an email. Sending and the digest unsubscribe are proven by `digest_test.exs` and `notification_unsubscribe_controller_test.exs`, not driven here. Never mint a token with `mix run` to reach the page.
- A browser in UTC reports `UTC`; the panel shows it as `Etc/UTC`.
- Immediate emails are sent by a background job a moment after the change. Reload `/dev/mailbox` if the email is not there yet.
- The email select saves after a short debounce; `ui select` waits for LiveView, so the `Saved.` flash is there by the next command.
- The unsubscribe link needs no session. Opening it only shows the question; only the `Unsubscribe` button changes the setting.
- `/dev/mailbox` opens the newest message. Take the unsubscribe link right after the email you want.
