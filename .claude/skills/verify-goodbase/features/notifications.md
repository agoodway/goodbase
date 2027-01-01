---
paths:
  - "app/apps/goodbase_web/lib/goodbase_web/live/notifications_live.ex"
  - "app/apps/goodbase_web/lib/goodbase_web/live/notification_settings_live.ex"
  - "app/apps/goodbase_web/lib/goodbase_web/controllers/notification_unsubscribe_controller.ex"
  - "app/apps/goodbase_web/lib/goodbase_web/notification_hook.ex"
  - "app/apps/goodbase/lib/goodbase/notifications.ex"
  - "app/apps/goodbase/lib/goodbase/notifications/**"
---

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

- Baseline state on a fresh `launch`: `$S/sql "select count(*) from notifications"` prints `0`.
- Signed in as the owner of `acme-corp`: `$S/sign-in user@example.com` prints `sign-in: signed in as user@example.com`.

- **Empty bell.** Run `$S/ui goto /dashboard/accounts/acme-corp`. `$S/ui attr 'role=button[name^="Notifications"]' aria-label` prints `Notifications` and `$S/ui count '#notification-bell-count'` prints `0`. Run `$S/ui click 'role=button[name="Notifications"]'` and `$S/ui wait '#notification-bell-empty'`. `$S/ui text '#notification-bell-empty'` prints `No notifications yet.` Run `$S/ui press Escape`; `$S/ui gone '#notification-bell-empty'` exits 0.
- **Invite an admin.** Run `eval "$($S/add-member newperson@example.com acme-corp Admin)"` and `NEWP=$MEMBERSHIP_ID`. Run `$S/sign-in user@example.com` and `$S/ui goto /dashboard/accounts/acme-corp`. `$S/ui attr 'role=button[name^="Notifications"]' aria-label` still prints `Notifications`: the person who acts is never notified.
- **Second user signs in.** Run `$S/sign-in newperson@example.com` and `$S/ui goto /dashboard/accounts/acme-corp`. `$S/ui attr 'role=button[name^="Notifications"]' aria-label` prints `Notifications, 1 unread` and `$S/ui text '#notification-bell-count'` prints `1`.
- **Bell panel.** Run `$S/ui click 'role=button[name^="Notifications"]'` and `$S/ui wait '#notification-bell-items'`. `$S/ui text '#notification-bell-items'` contains `You were added to Acme Corp`, and `$S/ui count '#notification-bell-items >> role=button[name="Mark read"]'` prints `1`. Run `$S/ui press Escape`.
- **Joined.** Run `eval "$($S/add-member third@example.com acme-corp Member)"`; the owner adds the third person. Run `$S/sign-in newperson@example.com` and `$S/ui goto /dashboard/accounts/acme-corp/notifications`. `$S/ui text '#notifications > * >> nth=0'` contains `third@example.com joined Acme Corp`.
- **Roles changed.** Run `$S/sign-in user@example.com`, `$S/ui goto /dashboard/accounts/acme-corp/users`, `$S/ui click 'role=button[name="Actions for newperson@example.com"]'`, `$S/ui click "#edit-roles-$NEWP"`, `$S/ui uncheck '#account-user-roles-form >> role=checkbox[name=/^Admin /]'`, `$S/ui check '#account-user-roles-form >> role=checkbox[name=/^Member /]'` and `$S/ui click '#account-user-roles-form button'`. `$S/ui text '#flash-info'` prints `Roles updated.` Run `$S/sign-in newperson@example.com` and `$S/ui goto /dashboard/accounts/acme-corp/notifications`. `$S/ui count '#notifications > *'` prints `3`, `$S/ui text '#notifications > * >> nth=0'` contains `Your roles changed` and `You now hold: Member.`, `$S/ui text '#notifications > * >> nth=2'` contains `You were added to Acme Corp`, and `$S/ui count '#notifications >> text=(unread)'` prints `3`.
- **Mark one read.** (notifications.mark_read: success) Run `$S/ui click 'role=button[name="Mark read"] >> nth=-1'`, which marks the oldest. `$S/ui count '#notifications >> text=(unread)'` prints `2` and `$S/ui attr 'role=button[name^="Notifications"]' aria-label` prints `Notifications, 2 unread`.
- **Filter.** Run `$S/ui select '#notifications-filters select >> nth=0' unread`. `$S/ui url` ends in `?status=eq.unread` and `$S/ui count '#notifications > *'` prints `2`.
- **Settings defaults.** Run `$S/ui goto /dashboard/accounts/acme-corp/settings/notifications`. `$S/ui count '#notification-source-members #kind-members-added'`, the same for `#kind-members-roles_changed` and for `#kind-members-joined` each print `1`. `$S/ui count '[id$="-source"]:has-text("CUSTOM")'` prints `0`: every marker reads `DEFAULT`. `$S/ui text '#kind-members-added-email >> option:checked'` prints `Off` and `$S/ui text '#kind-members-roles_changed-email >> option:checked'` prints `Digest`; `$S/ui text '#kind-members-roles_changed'` contains `Sent in your digest.` `$S/ui attr '#kind-members-joined' data-locked` prints `true`, `$S/ui text '#kind-members-joined'` contains `Your roles don't include this notification.`, and `$S/ui count '#kind-members-joined select:disabled'` and `$S/ui count '#kind-members-joined input:disabled'` each print `1`.
- **Override.** Run `$S/ui select '#kind-members-roles_changed-email' off`. `$S/ui text '#flash-info'` prints `Saved.`, `$S/ui text '#kind-members-roles_changed-email-source'` prints `CUSTOM` and `$S/ui count '#kind-members-roles_changed-reset'` prints `1`. Run `$S/ui click '#kind-members-added-in-app'`; `$S/ui count '#kind-members-added [id$="-source"]:has-text("CUSTOM")'` prints `1`. Reload with `$S/ui goto "$($S/ui url)"`. `$S/ui text '#kind-members-roles_changed-email >> option:checked'` prints `Off` and `$S/ui count '#kind-members-added-in-app:checked'` prints `0`.
- **Email.** Run `$S/ui select '#kind-members-roles_changed-email' immediate`; `$S/ui text '#flash-info'` prints `Saved.` Run `$S/sign-in user@example.com`, `$S/ui goto /dashboard/accounts/acme-corp/users`, `$S/ui click 'role=button[name="Actions for newperson@example.com"]'`, `$S/ui click "#edit-roles-$NEWP"`, `$S/ui check '#account-user-roles-form >> role=checkbox[name=/^Admin /]'` and `$S/ui click '#account-user-roles-form button'`. This also unlocks `#kind-members-joined` for newperson. `$S/mail newperson@example.com 'Your roles changed'` prints `subject: Your roles changed` first and contains `You now hold: Admin, Member.`, `/settings/notifications` and `Stop these emails:`. Run `LINK=$($S/mail newperson@example.com 'Your roles changed' | grep -o 'http[^[:space:]]*/notifications/unsubscribe/[^[:space:]]*')`.
- **Unsubscribe.** Run `$S/ui reset` and `$S/ui goto "$LINK"`. It prints `status 200`, and `$S/ui text 'role=heading[level=1]'` prints `Stop these emails?`. `$S/sql "select delivery from notification_preferences n join users u on u.id = n.user_id where u.email = 'newperson@example.com' and n.kind = 'members:roles_changed' and n.channel = 'email'"` prints `immediate`. Run `$S/ui click 'role=button[name="Unsubscribe"]'`. `$S/ui text 'role=heading[level=1]'` prints `You're unsubscribed`, `$S/ui count 'role=link[name="Notification settings"]'` prints `1`, and the same `sql` prints `off`.
- **Digest panel.** Run `$S/sign-in user@example.com` and `$S/ui goto /dashboard/accounts/acme-corp/settings/notifications`. `$S/ui text '#notification-digest #digest-inactive'` prints `Not active yet: save to start digests.` and `$S/sql "select count(*) from notification_digest_schedules s join users u on u.id = s.user_id where u.email = 'user@example.com'"` prints `0`. Run `$S/ui select '#digest-cadence' weekly`, `$S/ui wait '#digest-weekday'`, `$S/ui select '#digest-weekday' 5`, `$S/ui select '#digest-send-time' 16:00`, `$S/ui select '#digest-time-zone' America/Chicago` and `$S/ui click '#save-digest'`. `$S/ui text '#flash-info'` prints `Digest schedule saved.`, and `$S/ui text '#digest-next-send'` starts with `Next digest: Friday, ` and ends in ` at 16:00 (America/Chicago)`. `$S/sql "select s.cadence, s.weekday, s.send_time, s.time_zone, s.enabled from notification_digest_schedules s join users u on u.id = s.user_id where u.email = 'user@example.com'"` prints `weekly|5|16:00:00|America/Chicago|t`.
- **Digest off.** Run `$S/ui click '#digest-enabled'` and `$S/ui click '#save-digest'`. `$S/ui text '#digest-off'` prints `Digests are off.`, `$S/ui count 'text=Digests are off, so these show only in the app.'` prints `3`, and the same `sql` prints `weekly|5|16:00:00|America/Chicago|f`.
- **Digest API.** The route belongs to a person. Run `$S/ui reset`, then the `export` and `callback` lines of the preconditions and steps 1 to 5 of **OAuth token** in [JSON API](./api.md), then its **Headers for a person** step, which sets `AT` and `H` for `user@example.com` and `acme-corp`. `curl -s "${H[@]}" $API/me/notification-digest | jq -c '.data | [.cadence, .weekday, .send_time, .time_zone, .enabled]'` prints `["weekly",5,"16:00","America/Chicago",false]`. `curl -s -X PATCH "${H[@]}" -d '{"cadence":"daily","send_time":"08:30","time_zone":"Europe/Paris","enabled":true}' $API/me/notification-digest | jq -c '.data | [.cadence, .send_time, .time_zone, .enabled]'` prints `["daily","08:30","Europe/Paris",true]`, and its `.data.next_send_at` ends in `T07:30:00.000000Z` in winter or `T06:30:00.000000Z` in summer. `curl -s -w ' %{http_code}\n' -X PATCH "${H[@]}" -d '{"send_time":"07:10","time_zone":"Mars/Olympus"}' $API/me/notification-digest` prints `{"errors":{"time_zone":["is not a known time zone"],"send_time":["must be on a quarter hour (HH:00, HH:15, HH:30 or HH:45)"]}} 422`.
- **Stored state.** `$S/sql "select u.email, n.kind, n.read_at is not null from notifications n join users u on u.id = n.user_id order by n.inserted_at"` prints `newperson@example.com|members:added|t`, `third@example.com|members:added|f`, `newperson@example.com|members:joined|f`, `newperson@example.com|members:roles_changed|f` and `newperson@example.com|members:roles_changed|f`, one per line.
- **Proof.** After **Bell panel**, before Escape, run `$S/ui screenshot notifications/01-bell.png`. After **Roles changed**, run `$S/ui snapshot notifications/02-inbox.aria.txt` and `$S/ui screenshot notifications/02-inbox.png`. After **Settings defaults**, run `$S/ui screenshot notifications/03-settings.png`. After `goto "$LINK"` in **Unsubscribe**, run `$S/ui screenshot notifications/04-unsubscribe-ask.png`, and after the click, `$S/ui screenshot notifications/05-unsubscribed.png`. Save the **Stored state** output by running its command again with ` > "$RUN_DIR/notifications/06-rows.txt"` appended.

## Gotchas

- The person who makes a change is never notified of it, so one user alone never sees a notification. Every journey needs a second user.
- `members:joined` goes only to members who hold `members:invite`. After newperson loses Admin, that kind is locked on newperson's settings page.
- `members:added` emails are off by default because the invite already sends `You've been added to Acme Corp`. `members:roles_changed` and `members:joined` default to `digest`. Set a kind's email to `Immediately` before expecting a notification email right away.
- Digests are sent by a per-minute job that runs on its recurring schedule. Dev turns PgFlow's scheduler off (`cron_backend: :disabled`) and the verify database has no pg_cron, so no digest email reaches `/dev/mailbox` and the digest unsubscribe page has no link to open from an email. Sending and the digest unsubscribe are proven by `digest_test.exs` and `notification_unsubscribe_controller_test.exs`, not driven here. Never mint a token with `mix run` to reach the page.
- A browser in UTC reports `UTC`; the panel shows it as `Etc/UTC`.
- Immediate emails are sent by a background job a moment after the change. `mail` with a subject waits up to 10 seconds for it.
- The email select saves after a short debounce; `ui select` waits for LiveView, so the `Saved.` flash is there by the next command.
- The unsubscribe link needs no session. Opening it only shows the question; only the `Unsubscribe` button changes the setting.
- `mail` takes the newest email to the address with that subject.
- The bell panel stays in the page when closed, so `ui count` still finds its contents; check that it closed with `ui gone`.
- `add-member` gives one role. Unticking it leaves the person with no roles, so **Roles changed** ticks Member as it unticks Admin.
