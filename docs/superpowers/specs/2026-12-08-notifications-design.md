# Notifications design

## Intent

Goodbase has no way to tell a user that something happened. Every product built on it needs one: an inbox with an unread badge, emails, and a page where each person chooses what reaches them.

Goodcases already has this in `GC.Notifications` (`goodcases/app/lib/goodcases/notifications.ex` and `notifications/`, specs under `goodcases/openspec/specs/notification-*`). Bring its generic core into goodbase: a catalog of notification kinds, an inbox, per-kind and per-channel preferences, immediate and digest email, and the screens to manage them. A user app declares its own kinds and sends notifications without editing an upstream app.

## Goals

- A kind catalog built from source modules. A user app adds kinds through config, like permission features.
- One call for a user app to notify a list of users about something in an account, inside its own transaction.
- Two channels per kind: `in_app` (`immediate` or `off`) and `email` (`immediate`, `digest` or `off`). Each kind has defaults for both.
- Each user overrides any kind's delivery on any channel, per account, and can reset to the default. When both channels are `off`, no notification is created.
- A kind can require a permission. A user who lacks it gets nothing, and the settings page shows the kind locked.
- A bell with a live unread badge in the dashboard header, and an inbox page with filters and mark read.
- A Notifications settings page per account, linked from the user menu.
- Every email carries a link to the settings page and a one-click unsubscribe from that kind.
- A digest email on a schedule each user sets (cadence, time, time zone, on or off).
- REST operations and CLI commands for the inbox, preferences and digest schedule.
- Old notifications are deleted after a retention period.

## Non-goals

- Account-editable email templates (goodcases' Liquid `notification-templates`). Kinds render their own content in code.
- Channels other than in-app and email (SMS, web push, Slack). The channel list is fixed upstream.
- The digest "snapshot" of open work. Goodcases' digest lists open tasks as well as notifications; that is domain content. The goodbase digest replays notifications only.
- Goodcases' event log and recipient rules (`GC.Events`, `NotifyJob`, `Sweep`, `Recipients`). The user app decides who to notify.
- Audit logging of reads and preference changes, and PHI handling. A user app with those needs adds them.
- Notifying users outside an account (marketing, system announcements).
- Kinds a user cannot turn off. Security email (login links, email change) stays in `UserNotifier` and does not go through notifications.

## Anti-goals

- A user app having to edit `apps/goodbase` or `apps/goodbase_web` to add a kind or send a notification.
- A notification or email reaching someone who is no longer a member of the account, or who lacks the kind's permission.
- An email with no way to stop receiving it.
- A mistyped kind name that silently sends nothing.

## Constraints

- `apps/goodbase` and `apps/goodbase_web` are upstream apps: generic, extended through config and behaviours, never depending on a user app.
- The catalog must be readable where the user app's application is not started (migrations, release tasks, seeds), as the permission catalog is.
- Background work runs on PgFlow, which goodbase already starts. Enqueuing is a Postgres write, so it joins the caller's transaction.
- The permission system (`GoodBase.Authorization`, 2026-12-07 spec) is the gate. It has no per-permission options, so goodcases' `notifications:receive` with a `kinds` list does not carry over.
- Follow `DESIGN.md`, `app/AGENTS.md` and the existing dashboard layout and components.
- A new API route needs `just cli spec` and a CLI command (root `AGENTS.md`).

## Approaches

1. **Write a small engine in goodbase, modelled on goodcases (picked).** Same channel and delivery model, preference table, digest schedule table and schedule arithmetic, inbox query shape, PubSub topic and bell hook. Goodcases' event-driven creation is replaced by a direct `notify` call, and its case and task columns by a generic subject. This is how the roles port was done, and a goodcases developer will recognise it.
2. **Port goodcases' event pipeline as well.** Add an events table, have user apps emit events, and resolve recipients in kind modules. This gives replay and a sweep, but goodbase has no event log, and the user app already knows its recipients at the point it acts. It would be a second, larger project. Rejected.
3. **Store rendered text on each notification.** Simpler reads, but copy changes never reach old rows, and text about something the reader can no longer see stays visible. Goodcases avoids it for the same reason. Rejected in favour of rendering when read.

## Design

### Catalog

- `GoodBase.Notifications.Source` is a behaviour: `key/0` (e.g. `"members"`), `name/0` (the group heading on the settings page), `kinds/0`, and `render/2`.
- A kind has a `name` that starts with `"<source key>:"`, a `label` ("You were added to an account"), a `description`, `defaults` (`%{in_app: :immediate, email: :digest}`), and an optional `permission` from the permission catalog.
- The catalog is the upstream sources in code followed by the sources in config, in order:

  ```elixir
  config :goodbase, GoodBase.Notifications, sources: [MyApp.Billing.Notifications]
  ```

  Listing an upstream source raises, as with permission features.
- The catalog is validated when `:goodbase` starts: it raises on a duplicate name, a name without its source's prefix, an unknown permission, or a default the channel does not allow.
- `notify` and the preference functions raise `ArgumentError` for a kind outside the catalog.
- Kinds are additive. A removed kind's stored rows and preferences are ignored and deleted by retention. (My call. Goodcases enforces this with a snapshot test; goodbase can't, because the user app owns its kinds.)

Upstream kinds, so the system has real users and tests:

| Kind | Sent to | Permission | in_app | email |
|---|---|---|---|---|
| `members:added` You were added to an account | the added user | | immediate | off |
| `members:roles_changed` Your roles changed | the member whose roles changed | | immediate | digest |
| `members:joined` Someone joined the account | holders of `members:invite`, minus the actor | `members:invite` | immediate | digest |

`members:added` email defaults to `off` because the invite flow already sends the "you were added" email (`Accounts.deliver_account_user_added_notification`), and that email stays as it is.

### Sending

```elixir
GoodBase.Notifications.notify(account_id, "billing:invoice_overdue", user_ids,
  subject: {"invoice", invoice.id},
  params: %{"number" => invoice.number},
  actor_user_id: scope.user.id,
  dedupe_key: "invoice:#{invoice.id}:overdue"
)
```

- It may run inside the caller's transaction or outside one. In one transaction it inserts the rows and enqueues one PgFlow `DeliverJob` for them, so nothing is sent if the caller rolls back.
- For each user it drops the actor, any user who is not a member of the account, any user without the kind's permission, and any user whose deliveries both resolve to `off`.
- Each row takes its `in_app` and `email` from the user's preferences at that moment. Later preference changes do not change rows already created (goodcases "Delivery fixed at creation").
- With a `dedupe_key`, a second call for the same account, user, kind and key creates nothing. A caller that retries is safe.
- Returns `{:ok, count}`.
- `notify` emits `[:goodbase, :notifications, :notify, :stop]`, and sending emits `[:goodbase, :notifications, :email, :stop]`, with `account_id`, kind and counts only, so the debug log can capture them.
- `DeliverJob` broadcasts `{:notification, id}` for each `in_app` row on `"notifications:<account_id>:<user_id>"`, then sends the immediate emails. Running the broadcast from the job is what makes it after-commit.

### Rendering

- `Source.render(notification, scope)` returns `%{title: ..., body: ..., path: ...}` for the reader, or `path: nil` when the reader can no longer open the subject. It runs when the inbox lists the notification and when an email is built, so it re-checks access each time.
- An optional `render_email/2` overrides the email subject and body. Otherwise the email uses the title, body and a link to the path.

### Tables

Shapes follow goodcases' `create_notifications` and `create_notification_preferences` migrations, with the case columns replaced by a generic subject.

- `notifications`: `account_id`, `user_id`, `kind`, `subject_type`, `subject_id` (text, nullable), `params` (jsonb), `actor_user_id` (nullable), `dedupe_key` (nullable), `in_app`, `email`, `read_at`, `email_attempts`, `email_lease_until`, `email_sent_at`, `email_failed_at`, `email_skipped_at`, `email_skip_reason`, `digest_sent_at`, `inserted_at`. Unique on `(account_id, user_id, kind, dedupe_key)` where the key is not null. Check constraints as in goodcases (delivery values, both-off forbidden, at most one terminal email marker, digest marker only on digest rows). Indexes for the inbox, unread count, pending digest and pending email.
- `notification_preferences`: `account_id`, `user_id`, `kind`, `channel`, `delivery`. Unique on `(account_id, user_id, kind, channel)`. A missing row means the kind's default.
- `notification_digest_schedules`: `account_id`, `user_id`, `cadence`, `weekday`, `send_time`, `time_zone`, `enabled`, `next_send_at`, `sending_until`, `completed_occurrence_at`. Unique on `(account_id, user_id)`.
- Removing a member (`Accounts.delete_account_member`) deletes their notifications, preferences and schedule in that account in the same transaction. Goodcases does this in its retention run; doing it at removal is simpler, and goodbase has only one kind of membership. (My call.)

### Preferences

- Preferences belong to a user in an account, as in goodcases. Muting a kind in one account leaves it on in another.
- A user can set and reset overrides for every kind, including kinds they cannot receive. Those overrides are kept and apply once the permission is granted.
- `GoodBase.Notifications.preferences(scope)` returns, for every kind and channel, the effective delivery, whether it is a `default` or an `override`, and `allowed`.
- `update_preferences(scope, entries)` applies a list of `{kind, channel, delivery}` entries all or none. A `nil` delivery removes the override.

### Email

- Immediate emails are sent by `DeliverJob`, with goodcases' durable state: at most 5 provider attempts, a send lease, and one terminal marker. A per-minute `SweepJob` re-enqueues rows whose job was lost, as goodcases' email recovery does.
- Just before sending, the job re-checks membership and the kind's permission. If either is gone, the row is marked skipped (`ineligible`) and stays in the inbox. Users with an unconfirmed email are skipped (`unconfirmed_email`).
- Every email has a footer that links to the account's Notifications settings page and gives a one-click unsubscribe link. The email also sets `List-Unsubscribe` and `List-Unsubscribe-Post` headers. The link carries a signed token for `(user, account, kind)` and works without logging in. Opening it (GET) changes nothing and shows a page with an Unsubscribe button, since mail scanners follow links. The button, and a mail client's one-click POST to the same URL, set that kind's `email` delivery to `off`; the page then confirms and links to the settings. (My call: goodcases has only the settings link, and mail providers now expect one-click unsubscribe.)
- Digest emails run in two PgFlow jobs, as in goodcases, not in the sweep. A per-minute `DigestJob` finds enabled schedules whose `next_send_at` has passed, enqueues one `SendDigestJob` per occurrence and moves `next_send_at` to the next slot after now, in one transaction per schedule. Slots missed during downtime collapse into one digest. (My call, following goodcases.)
- `SendDigestJob` takes the schedule's lease and marks the occurrence complete before calling the mailer, so an occurrence is sent at most once. It sends one email per user per account listing the pending digest notifications up to the dispatch time, grouped by kind, at most 25 per kind, then marks them `digest_sent_at`. A digest with nothing to list sends nothing. A failed send is not retried within its occurrence: its notifications wait for the next digest. (My call, following goodcases.)
- At send time the digest re-checks membership and a confirmed email for the whole digest, and each notification's kind: a notification whose kind left the catalog or whose permission the recipient lost is left out and marked sent. (My call: goodcases does not re-check the kind.)
- A digest's unsubscribe link and `List-Unsubscribe` header turn the digest off for that account, since a digest holds several kinds. Pending notifications stay pending and go out when the digest is turned back on. (My call.)
- Schedule arithmetic, quarter-hour send times and IANA time zone validation come from `GC.Notifications.Schedule` nearly verbatim, with the `tz` library as the time zone database. (My call: goodbase had none.)
- The default schedule is weekdays at 07:00. A schedule row is created the first time a digest-routed notification is created for the user, in `Etc/UTC`. Goodcases' rules for activating a schedule exist for the snapshot, which goodbase leaves out.

### Inbox UI

- A bell in the dashboard header (`layouts/dashboard.html.heex`) for account pages, with an unread count badge (shown as "99+" above 99). It opens a dropdown of the 10 newest notifications with mark read, mark all read, and a link to the inbox.
- An inbox page at `/dashboard/accounts/:slug/notifications`: newest first, LiveFilter filters for unread and kind (per `app/AGENTS.md` "Filtering lists"), mark read per item and for all, and load more by cursor.
- Each item shows its title, body, kind label and relative time. It links to its path when there is one; otherwise it is plain text.
- A `NotificationHook`, attached in the `:account_scoped` live_session as in goodcases, subscribes the page to the user's topic and updates the badge live. The inbox page also inserts new items as they arrive.

### Settings UI

- A Notifications page at `/dashboard/accounts/:slug/settings/notifications`, open to every member with no permission, linked from the dashboard user menu. It shows and changes only the viewer's own settings in that account.
- A grid of kinds grouped by source name. Each kind shows its label, its description, an `in_app` control (On/Off), an `email` control (Immediately/Digest/Off), whether each value is the default, and a reset when it has an override. Each change saves at once. Each row fits a 360px viewport.
- Kinds the viewer lacks the permission for are shown locked, with their stored values visible and the explanation that their roles don't include this notification. The page exports `permissions_changed/1`, so the locks refresh live when roles change.
- An Email digest panel with on/off, cadence, weekday (for weekly), send time and time zone, saved with a button because its fields only make sense together. Without a saved schedule, the time zone starts as the browser's. The zone select offers a curated list of common zones plus the browser's and the stored one; the API takes any IANA name. It shows the next send time once saved. (My call: goodcases neither prefills the zone nor lists more than US zones.)

### API and CLI

Upstream routes in `GoodBaseWeb.Router` under `[:api, :api_authenticated]`, next to `/me`. Each action declares `access` with `permission: nil`: reads need the key's `api:read`, and marking read or patching needs `api:write`.

- `GET /me/notifications` (`unread`, `kind`, `limit` 1 to 500, `after` cursor)
- `POST /me/notifications/read` (`ids` or `all: true`, returns `read_count`)
- `GET /notification-kinds`
- `GET` and `PATCH /me/notification-preferences`
- `GET` and `PATCH /me/notification-digest`

Each operation is documented in the OpenAPI spec with its 422 responses. `clients/cli` gets one resource per API path in `src/commands/base.rs`, following the existing resource pattern, each with a help file under `help/`:

- `notifications` with `list` (the default; `--query` takes `unread`, `kind`, `limit` and `after`) and `read` (`--body '{"ids": [...]}'` or `'{"all": true}'`)
- `notification-kinds` with `list`
- `notification-preferences` with `get` (the default) and `set` (`--body '{"entries": [...]}'`)
- `notification-digest` with `get` (the default) and `set` (`--body` with the schedule fields)

### Retention

A daily PgFlow cron job deletes notifications older than `retention_days` (config, default 90) and rows of kinds no longer in the catalog. Expired rows are excluded from the inbox and email selection before then.

## Phasing

1. Catalog, `notify`, the bell and inbox, the settings grid, immediate email with unsubscribe, retention, the API and CLI for inbox and preferences, and the upstream `members:*` kinds.
2. Digest: the schedule table and settings section, the digest email, and the digest API and CLI.

Phase 1 was usable alone: `digest` was accepted as a delivery from the start, and digest rows waited in the inbox until phase 2 sent them. (My call. Splitting kept the first review to one coherent piece.)

## Left to the builder

- Module layout under `GoodBase.Notifications` and `GoodBaseWeb`, and how the catalog is cached.
- Query shapes for the inbox and unread count, following goodcases' indexes.
- Exact markup, following `DESIGN.md` and the existing dashboard components. `GCWeb.Components.NotificationBell`, `GCWeb.NotificationLive` and `GCWeb.NotificationSettingsLive` are references for behaviour, not markup.
- Tests: catalog validation, `notify`'s filtering (actor, non-member, permission, both off, dedupe, rollback), delivery fixed at creation, the send-time recheck, unsubscribe tokens, schedule arithmetic, retention, member removal cleanup, and LiveView tests for the bell, the inbox and the settings page, including the live lock refresh. Add a notifications feature file to `.claude/skills/verify-goodbase/features/`.
- A short section in the upstream docs showing a user app declaring a source and sending a notification.
