# Notifications Phase 2 (Digest) Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Send the digest emails that phase 1 only stores. Each member sets a digest schedule per account: on or off, a cadence, a weekday, a send time and a time zone. At each scheduled time they get one email that lists the notifications routed to the digest since the last one. The settings page, the API and the CLI read and change the schedule.

**Architecture:** A new `notification_digest_schedules` table and a `GoodBase.Notifications.Digest` module in `apps/goodbase`, modelled on goodcases' `GC.Notifications.Digest`, `Schedule` and `DigestSchedule`, without the snapshot, audit, templates and case visibility. Two PgFlow jobs run it:

- `DigestJob` runs every minute. It finds due schedules, enqueues one `SendDigestJob` per occurrence and advances `next_send_at`, in one transaction per schedule.
- `SendDigestJob` takes a lease on the schedule, gathers the pending digest rows, sends one email and stamps the rows `digest_sent_at`.

Time zone arithmetic uses the `tz` library. `apps/goodbase_web` adds a Digest panel to the settings page, a digest unsubscribe link, and the API operations. `clients/cli` gets a `notification-digest` resource.

**Tech Stack:** Elixir, Ecto, PostgreSQL, PgFlow, Swoosh, `tz`, Phoenix 1.8 LiveView, Phoenix.Token, open_api_spex, ExUnit, Rust (CLI).

**Spec:** `docs/superpowers/specs/2026-12-08-notifications-design.md`, phase 2: the digest schedule table, the "Digest emails" and default-schedule bullets, the Digest settings section, and `GET`/`PATCH /me/notification-digest`. Phase 1 is on `master`; read `apps/goodbase/lib/goodbase/notifications.ex` and `notifications/` before starting.

**Behaviour reference:** goodcases at `20900a2727876f278428de60b349e856f5c50d0e` (`git clone https://github.com/agoodway/goodcases`):

- `app/lib/goodcases/notifications/schedule.ex`: take it almost verbatim.
- `app/lib/goodcases/time_zone.ex`: `local_instant/4`, `valid?/1` and `validate/2`.
- `notifications/digest_schedule.ex`: the changeset.
- `notifications/digest.ex`: dispatch, send, stamping.
- `digest_job.ex` and `send_digest_job.ex`.
- `notifications.ex`, lines 243–295 (activation) and 931–1043 (schedule reads and writes).
- The digest table in `priv/repo/migrations/20261019100001_create_notification_preferences.exs`, lines 34–74.
- Tests:
  - `test/goodcases/notifications/digest_test.exs`
  - the "next send time" and "digest schedule" blocks of `preferences_test.exs`
  - the digest cases of `notification_api_test.exs` and `notification_settings_live_test.exs`

Leave out everything about the snapshot, audit, `Templates`/Liquid, cases, practices, visibility, `stale_reviews`, `ScheduleCheck` and `practice_zone`.

## Decisions this plan adds to the spec

Review these first. Each is marked "(My call.)" in the spec once Task 10 syncs it.

1. **`tz` is the time zone database.** Add `{:tz, "~> 0.28"}`, as goodcases does, and `config :elixir, :time_zone_database, Tz.TimeZoneDatabase`. Goodbase has no time zone database today, so `DateTime.shift_zone/2` only knows UTC. Leave tz's automatic updates off; a dependency bump brings new IANA data.
2. **Two jobs, not the sweep.** The spec says "the sweep finds enabled schedules". Goodcases uses a dispatcher job and a send job, and this plan follows it, because the lease, occurrence and retry rules depend on that split. The immediate-email sweep is unchanged.
3. **Missed slots collapse.** After downtime, a schedule that missed several slots sends one digest, and the next slot is computed from now.
4. **A failed send is not retried within its occurrence.** The rows stay pending and go out with the next digest. The provider is called at most once per occurrence, so retries never produce duplicates.
5. **The digest re-checks each row's kind at send time, unlike goodcases.** It drops a row whose kind left the catalog or whose kind permission the recipient no longer holds, and still stamps it, so it is never sent later. This keeps the spec's anti-goal "an email reaching someone who lacks the kind's permission". Membership and a confirmed email are checked once for the whole digest, as in goodcases.
6. **Digest unsubscribe turns the digest off.** The spec says every email carries a one-click unsubscribe "from that kind", but a digest holds several kinds. Its link and `List-Unsubscribe` header set the schedule's `enabled` to false for that account. Pending rows stay pending, and turning the digest back on sends them.
7. **The time zone field is prefilled from the browser.** Goodcases never does this. LiveSocket sends `Intl.DateTimeFormat().resolvedOptions().timeZone` as a connect param, and the settings form uses it when the member has no saved schedule. A schedule created implicitly by `notify/4` uses `Etc/UTC`, because no browser is involved.
8. **The time zone select has a curated list.** It offers about 20 common zones spread across continents, plus `Etc/UTC`, the member's browser zone and their stored zone. The API accepts any valid IANA name. A full list would need a second dependency (`tz_extra`); add it later if members ask.
9. **The digest form saves with a button.** The kind rows save on every change, but a schedule's fields only make sense together, so the Digest panel has a "Save digest schedule" button, as in goodcases.

## Global constraints

- All Elixir paths are under `app/`. Run `mix` from `app/` and `just` from the repo root.
- `apps/goodbase` and `apps/goodbase_web` are upstream apps: nothing product-specific, and no dependency on a user app. `apps/goodbase` names no `GoodBaseWeb` module in code; URLs come from the configured `links` module.
- The schedule belongs to a user in an account, like preferences. Removing a member deletes their schedule in that account.
- Cadences are exactly `daily`, `weekdays` (Monday to Friday) and `weekly` (on ISO `weekday` 1–7). Send times are on a quarter hour. Default: weekdays at 07:00, weekday 1, `Etc/UTC`, enabled.
- Times are stored in UTC (`next_send_at`, `utc_datetime_usec`). `send_time` is local wall-clock time in `time_zone`.
- Error messages never echo the submitted value (a time zone name may be anything).
- Telemetry and logs carry ids, kind names, outcomes and counts only. No email addresses, no `params`.
- `config :goodbase, GoodBase.Notifications, email_enabled: false` sends no digests: dispatch still advances schedules but enqueues nothing.
- Follow `DESIGN.md` and `app/AGENTS.md`, and build from the shared components already used on the settings page.
- Re-read every file before modifying it. Other threads may be changing it.
- Do not commit. The owner commits.
- Finish with `mix precommit` and `just cli check` passing.

## Review Focus

- **One email per occurrence.** A duplicate `SendDigestJob`, a retry, or two dispatchers never send twice. The lease (`sending_until`) and `completed_occurrence_at` decide this, and the schedule is completed before the provider call. Pinned in Task 5.
- **Downtime.** A schedule two slots overdue gets one occurrence, its next send is in the future, and a second dispatch in the same minute enqueues nothing. Pinned in Task 4.
- **Enqueue fails.** `next_send_at` does not advance, so the next run retries. Pinned in Task 4.
- **Daylight saving.** 07:00 local stays 07:00 local across both transitions. A time in the spring-forward gap moves to the first valid instant after it. An ambiguous time takes the earlier instant. Pinned in Task 1.
- **Lost access.** A member removed between dispatch and send gets nothing. A row whose kind permission was lost is left out of the email but stamped. Pinned in Task 5.
- **A failed send loses nothing.** The rows stay pending and appear in the next digest. Pinned in Task 5.
- **Cross-account and cross-user isolation.** A digest lists only its own account's and user's rows. A digest unsubscribe token cannot be used as a kind token, or for another user or account. Pinned in Tasks 5 and 6.
- **Delivery fixed at creation still holds.** Switching a kind from digest to off leaves its pending rows pending, and they are sent. Pinned in Task 5.

---

### Task 1: Time zone database and schedule arithmetic

**Files:**
- Modify: `apps/goodbase/mix.exs` (add `{:tz, "~> 0.28"}`), `config/config.exs` (`config :elixir, :time_zone_database, Tz.TimeZoneDatabase`), `mix.lock`
- Create: `apps/goodbase/lib/goodbase/notifications/schedule.ex`, `apps/goodbase/lib/goodbase/time_zone.ex`
- Test: `apps/goodbase/test/goodbase/notifications/schedule_test.exs`

**Interfaces:**
- `GoodBase.TimeZone.valid?(name) :: boolean()` is true for a 1–255 character name that `DateTime.now(name)` accepts. Links (`US/Eastern`) and fixed zones (`Etc/GMT+5`, `UTC`) are valid, and names are stored as given.
- `GoodBase.TimeZone.local_instant(date, time, zone) :: {:ok, DateTime.t()} | {:error, term()}` handles a gap by taking the instant after it, and an ambiguous time by taking the first instant.
- `GoodBase.Notifications.Schedule.default/0` returns `%{cadence: :weekdays, weekday: 1, send_time: ~T[07:00:00], time_zone: "Etc/UTC"}`.
- `Schedule.next_after(fields, now)` returns the first send time strictly after `now`, in UTC, with second precision and the `{0, 6}` microsecond field. It scans local days 0..8 from today in the zone and never adds fixed hours.

- [ ] **Step 1: Write the failing tests** (the cases from goodcases' "next send time" block):
  - Daily 07:00 America/New_York. From `2026-03-07T13:00:00Z` the result is `2026-03-08T11:00:00Z`. From `2026-10-31T12:00:00Z` it is `2026-11-01T12:00:00Z`.
  - 02:30 on 2026-03-08 in New York becomes 03:00 local (`07:00Z`).
  - 01:30 on 2026-11-01 in New York becomes `05:30Z`.
  - The default schedule from Friday `2026-10-16T08:00:00Z` gives Monday `2026-10-19T07:00:00Z`.
  - Weekly Friday 16:00 America/Chicago from a Friday 22:00Z (after the slot) gives the following Friday.
  - A `now` exactly on a slot gives the next slot, not the same one.
  - `valid?` accepts `America/New_York`, `US/Eastern` and `Etc/UTC`, and rejects `Mars/Olympus`, `""` and a 256-character string.
- [ ] **Step 2: Run to verify they fail**
- [ ] **Step 3: Implement.** Run `mix deps.get`. Check that `mix test` in both apps still passes once the database is configured: no existing code should depend on UTC-only shifting.
- [ ] **Step 4: Run to verify they pass**

---

### Task 2: Schedule table, schema and job registration

**Files:**
- Create: `apps/goodbase/priv/repo/migrations/<timestamp>_create_notification_digest_schedules.exs` and `<timestamp>_compile_notification_digest_jobs.exs`
- Create: `apps/goodbase/lib/goodbase/notifications/digest_schedule.ex`, `digest_job.ex`, `send_digest_job.ex` (the jobs as thin shells for now)
- Modify: `config/runtime.exs` (append `GoodBase.Notifications.DigestJob` and `GoodBase.Notifications.SendDigestJob` to the PgFlow `jobs:` list)
- Test: `apps/goodbase/test/goodbase/notifications/tables_test.exs` (extend)

**Interfaces:**
- `notification_digest_schedules`, copied from goodcases' table:
  - `id`.
  - `account_id` and `user_id`: foreign keys with `on_delete: :delete_all`.
  - `cadence` text.
  - `weekday` integer, default 1.
  - `send_time` time.
  - `time_zone` text.
  - `enabled` boolean, default true.
  - `next_send_at` utc_datetime_usec, not null.
  - `sending_until` and `completed_occurrence_at`: nullable utc_datetime_usec.
  - Timestamps.
  - Checks: `cadence IN ('daily','weekdays','weekly')`; `weekday BETWEEN 1 AND 7`; send time on a quarter hour with zero seconds; `char_length(time_zone) BETWEEN 1 AND 255`.
  - Indexes: unique `(account_id, user_id)`; `notification_digest_schedules_due_index` on `next_send_at WHERE enabled`; `user_id`.
- `DigestSchedule` schema: `cadence` is `Ecto.Enum [:daily, :weekdays, :weekly]`. `changeset/2` is goodcases':
  - Every field is required, cast with `empty_values: []`.
  - A string `send_time` matching `HH:MM` gets `":00"` appended; anything else is invalid.
  - The minute must be a multiple of 15 and seconds zero, with the message `must be on a quarter hour (HH:00, HH:15, HH:30 or HH:45)`.
  - `weekday` must be 1–7.
  - The time zone uses `GoodBase.TimeZone.valid?/1`, with the message `is not a known time zone`.
- The job migration follows `20261208214731_compile_notification_jobs.exs`:
  - `notification_digest_dispatch`: 1 attempt, timeout 120, cron `* * * * *`.
  - `notification_digest_send`: 3 attempts, base delay 60, timeout 120.
  - The pg_cron block, the prune list and `down` work as in that migration.

- [ ] **Step 1: Write the failing tests.** Insert rows with `Repo.insert_all` and assert that the database rejects each of these: `cadence 'hourly'`, `weekday 8`, `send_time 07:10`, and a second row for the same account and user. Assert that `PgFlow.enqueue(GoodBase.Notifications.SendDigestJob, %{})` returns `{:ok, _}`.
- [ ] **Step 2: Run to verify they fail**
- [ ] **Step 3: Implement**
- [ ] **Step 4: Run to verify they pass.** Run `mix ecto.rollback -n 2 && mix ecto.migrate` once.

---

### Task 3: Schedule reads, writes and activation

**Files:**
- Modify: `apps/goodbase/lib/goodbase/notifications.ex`
- Test: `apps/goodbase/test/goodbase/notifications/digest_schedule_test.exs`

**Interfaces:**
- `digest_schedule(scope) :: map()` returns the effective schedule: `%{cadence, weekday, send_time, time_zone, enabled, next_send_at, active}`.
  - With no row, it returns the default with `enabled: true`, a computed `next_send_at` and `active: false`, and writes nothing.
  - With a row, it returns the row's fields with `active: true`.
- `change_digest_schedule(scope, attrs) :: Ecto.Changeset.t()` validates against the stored row, or the default, without writing. The form uses it.
- `update_digest_schedule(scope, attrs) :: {:ok, map()} | {:error, Ecto.Changeset.t()}`:
  - Applies the changeset to the stored row, or the default.
  - Recomputes `next_send_at` from now on every save.
  - Upserts on `(account_id, user_id)` and returns `digest_schedule/1`'s shape.
  - Requires membership through `Authorization.authorize/2` with no permission. A non-member gets `{:error, :unauthorized}`.
- **Activation in `notify/4`:** inside its transaction, for every inserted row with `email: :digest`, it inserts the default schedule (`enabled: true`, `Etc/UTC`, `next_send_at = Schedule.next_after(default, now)`) with `on_conflict: :nothing` on `(account_id, user_id)`. An existing row, enabled or disabled, is never touched.
- `disable_digest(user_id, account_id) :: {:ok, account} | {:error, :not_found}` is for the unsubscribe link (Task 6).
  - For a member, it upserts the schedule with `enabled: false`, keeping the stored fields, or the default fields when there is no row.
  - It returns `{:error, :not_found}` for a non-member, like `unsubscribe_target/3`.
- `delete_member_data/2` also deletes the member's schedule in that account.

- [ ] **Step 1: Write the failing tests**
  - GET with no row returns the default (`active: false`) and leaves no row.
  - A save persists the row. Changing only the time zone keeps the other fields, and the returned `next_send_at` is 07:00 in the new zone, in UTC.
  - An unknown zone, `07:10`, `7am`, `hourly` and weekday 8 each return a changeset error on the right field, and the stored row is unchanged.
  - A save that turns the schedule off and on again gives a future `next_send_at`.
  - `notify/4` of a kind whose email resolves to `:digest` creates the default schedule. A second notify leaves it alone. A disabled schedule stays disabled. A kind routed `:immediate` creates no schedule. Use `members:roles_changed`, or set `fixture:ping` email to `:digest` with `update_preferences/2`.
  - `notify/4` rolled back by its caller leaves no schedule.
  - Removing a member deletes their schedule in that account only.
  - A non-member's `update_digest_schedule/2` is `{:error, :unauthorized}`.
- [ ] **Step 2: Run to verify they fail**
- [ ] **Step 3: Implement**
- [ ] **Step 4: Run to verify they pass**

---

### Task 4: Dispatch

**Files:**
- Create: `apps/goodbase/lib/goodbase/notifications/digest.ex` (`dispatch/1`)
- Modify: `digest_job.ex`
- Test: `apps/goodbase/test/goodbase/notifications/digest_test.exs` (a "dispatch" describe)

**Interfaces:**
- `Digest.dispatch(opts \\ []) :: %{"dispatched" => n} | %{"skipped" => true}` follows goodcases' `dispatch/2`:
  - **One runner.** It holds the session advisory lock `hashtext('notification_digest_dispatch')` on a checked-out connection, as `Sweep.run/0` does. A run that finds the lock taken returns `%{"skipped" => true}`. Extract the lock helper from `Sweep` into a shared private module only if both copies would otherwise be identical.
  - **Batches.** It selects ids of `enabled and next_send_at <= now`, ordered by `next_send_at, id`, 200 at a time. It loops while a batch is full and less than 40 s have passed.
  - **Per schedule,** in its own transaction:
    1. Re-select the row with `FOR UPDATE SKIP LOCKED` and the same conditions.
    2. When email is enabled, enqueue `SendDigestJob` with `%{"schedule_id", "occurrence" => next_send_at (ISO 8601), "cutoff" => now (ISO 8601)}`.
    3. Set `next_send_at = Schedule.next_after(schedule, now)`.
    
    A failed enqueue rolls back the advance.
  - `opts[:now]` and `opts[:enqueue]` exist for tests only. With `:enqueue`, the test captures or fails enqueues without PgFlow running.
- `DigestJob.run/1` calls `dispatch/0`.

- [ ] **Step 1: Write the failing tests**
  - A due schedule enqueues one send with its old `next_send_at` as the occurrence, and the schedule advances.
  - **Downtime:** a schedule due two days ago dispatches once, its next send is within 24 h in the future, and a second dispatch dispatches 0.
  - **Enqueue fails:** `next_send_at` is unchanged.
  - With `email_enabled: false`, nothing is enqueued and the schedule still advances.
  - A disabled schedule is not dispatched and its `next_send_at` stays frozen.
  - With batch 2 (set by an option) and 3 due schedules, all 3 dispatch.
  - A held advisory lock makes the run skip.
- [ ] **Step 2: Run to verify they fail**
- [ ] **Step 3: Implement**
- [ ] **Step 4: Run to verify they pass**

---

### Task 5: Sending a digest

**Files:**
- Modify: `apps/goodbase/lib/goodbase/notifications/digest.ex` (`send_occurrence/1`, `build_email/3`), `send_digest_job.ex`, `emails.ex` (share the footer and the eligibility check where that removes duplication)
- Test: `apps/goodbase/test/goodbase/notifications/digest_test.exs` (a "send" describe)

**Interfaces:**
- `Digest.send_occurrence(%{"schedule_id", "occurrence", "cutoff"}) :: {:ok, :sent | :empty | :skipped | :failed | :done} | {:ok, :busy}` follows goodcases' `send_occurrence/1` without the audit. The steps, in order:
  1. **Email disabled:** return `:done` and touch nothing.
  2. **Lease.** One `update_all ... select` sets `sending_until = now + 150s` where the id matches, `completed_occurrence_at` is null or earlier than the occurrence, and `sending_until` is null or past. No match returns `:busy` when the occurrence is still incomplete, and `:done` otherwise.
  3. **Schedule disabled since dispatch:** complete it (`completed_occurrence_at = occurrence`, `sending_until = nil`) and return `:skipped`. Rows stay pending.
  4. **Recipient check.** The user's email is confirmed and `Authorization.load_scope/2` succeeds for the account. Otherwise complete and return `:skipped`, with rows pending.
  5. **Gather.** Pending rows are this account and user's rows with `email = :digest`, `digest_sent_at IS NULL` and `live_since() < inserted_at <= cutoff`. Read rows are included. Rows whose kind left the catalog, or whose kind permission the scope lacks, are dropped from the email (decision 5). The rest are grouped by kind in catalog order. Each group lists at most 25 rows, newest first, rendered with `Notifications.render/2`, and keeps its full count.
  6. **Empty** (no group left): stamp, complete, return `:empty`, send nothing.
  7. **Complete before the provider call,** keeping the lease, then build and send through `GoodBase.Mailer`.
  8. **Success:** stamp, clear the lease, return `:sent`. **Failure:** clear the lease and return `:failed`. Log `digest schedule <id> send failed; its notifications wait for the next digest` with ids only. Rows stay pending.
- **Stamping** sets `digest_sent_at = now` on every pending row in the window, including dropped rows and rows past the 25 listed. Never stamp on failure.
- `SendDigestJob.run/1` raises on `{:ok, :busy}`, so PgFlow retries, and otherwise returns `%{"outcome" => ...}`.
- **Telemetry:** `[:goodbase, :notifications, :digest, :stop]` with `%{count: listed_rows}` and `%{account_id, outcome}`.
- **The email**, text only, like phase 1:
  - Subject: `<account name>: your notification digest`.
  - Body: per group, a line `<kind label> (<count>)`, then for each listed row `  - <title>` followed by an indented absolute link when it has a path. Add `  and <n> more` when the count exceeds the rows listed.
  - Footer: `You get this digest because of your notification settings in <account name>.`, then `Change them: <settings_url>`, then `Stop digest emails: <digest_unsubscribe_url>`.
  - Headers: `List-Unsubscribe` with the digest unsubscribe URL, and `List-Unsubscribe-Post: List-Unsubscribe=One-Click`.

- [ ] **Step 1: Write the failing tests** (adapted from goodcases' "replay" and "sending" blocks):
  - **Sent:** two `fixture:ping` digest rows and one `members:roles_changed` row give one email with both groups in catalog order, links, the footer and the headers, and all three rows stamped.
  - Read rows are still sent. Rows already stamped and immediate rows are not.
  - **Cap:** 27 rows give `Ping (27)`, 25 items and `and 2 more`, and all 27 are stamped.
  - **Quiet day:** no pending rows gives `:empty`, no email, and the occurrence completed.
  - **Two accounts:** separate emails, each listing only its own account's rows, with the account name in the subject.
  - **Send fails** (`FailingMailerAdapter`): `:failed`, nothing stamped, lease cleared. The next occurrence sends all rows.
  - **Duplicate occurrence:** a held lease gives `:busy`, which the job raises on. After release, the first run is `:sent` and the second `:done`, with exactly one email.
  - An expired lease is taken over. A stale occurrence (`completed_occurrence_at` later than it) is `:done`.
  - A row created after the cutoff is not sent and waits for the next occurrence.
  - **Disabled after dispatch:** `:skipped`, rows pending.
  - **Removed member:** `:skipped` and no email. **Unconfirmed email:** `:skipped`, rows pending.
  - **Lost kind permission:** a `fixture:restricted_ping` row is left out and stamped, while a `fixture:ping` row in the same digest is sent.
  - A kind removed from the catalog is left out and stamped, and nothing raises. A source whose `render/2` raises shows the kind label.
  - Switching `fixture:ping` email to `:off` after a digest row was created still sends that row.
  - With `email_enabled: false` the result is `:done` and nothing is touched.
  - Telemetry carries no email address or params.
- [ ] **Step 2: Run to verify they fail**
- [ ] **Step 3: Implement**
- [ ] **Step 4: Run to verify they pass**

---

### Task 6: Digest unsubscribe link

**Files:**
- Modify: `apps/goodbase/lib/goodbase/notifications/links.ex` (add `digest_unsubscribe_url(user_id, account_id) :: String.t()`), `apps/goodbase/test/support/fixtures/notifications_fixtures.ex` (`TestLinks`)
- Modify: `apps/goodbase_web/lib/goodbase_web/notification_links.ex`, `controllers/notification_unsubscribe_controller.ex`, `controllers/notification_unsubscribe_html/show.html.heex`
- Test: `apps/goodbase_web/test/goodbase_web/controllers/notification_unsubscribe_controller_test.exs`, `apps/goodbase_web/test/goodbase_web/notification_links_test.exs` (create if absent)

**Interfaces:**
- **Token.** Same salt and max age as the kind token. The payload is `%{"u", "a", "d" => true}` with no `"k"`. `NotificationLinks.verify/1` returns `{:ok, {:kind, user_id, account_id, kind}}` or `{:ok, {:digest, user_id, account_id}}`. Update its callers. A token holding both `"k"` and `"d"`, or neither, is `:error`.
- **The pages.**
  - GET on a digest token shows `Stop digest emails?` with the text `You'll stop getting digest emails from <account>. Your notifications still show in the app.` and an `Unsubscribe` button. It changes nothing.
  - POST calls `Notifications.disable_digest/2` and shows `Digest emails are off` with a `Notification settings` link.
  - A bad token, or one for a non-member, shows the existing `state: :expired` view of `show.html.heex`. The page gains a `:digest` variant of its confirm and done states; keep one template.
- The routes do not change; the same `/notifications/unsubscribe/:token` serves both token types.

- [ ] **Step 1: Write the failing tests**
  - GET with a digest token changes nothing. POST disables the schedule, creating a disabled row when none existed.
  - A tampered token, an expired token (`max_age` in the past) and a token for another account where the user is not a member each change nothing.
  - A kind token still works exactly as in phase 1.
  - A digest token's payload cannot be read as a kind.
- [ ] **Step 2: Run to verify they fail**
- [ ] **Step 3: Implement**
- [ ] **Step 4: Run to verify they pass**

---

### Task 7: Digest panel on the settings page

**Files:**
- Modify: `apps/goodbase_web/lib/goodbase_web/live/notification_settings_live.ex`
- Modify: `apps/goodbase_web/assets/js/app.js` (connect params)
- Test: `apps/goodbase_web/test/goodbase_web/live/notification_settings_live_test.exs`

**Interfaces:**
- **Connect params.** `app.js` adds `time_zone: Intl.DateTimeFormat().resolvedOptions().timeZone` to the LiveSocket `params`. The page reads it with `get_connect_params(socket)["time_zone"]` when connected and keeps it only if `GoodBase.TimeZone.valid?/1` accepts it.
- **The panel.** A `<.panel id="notification-digest" title="Email digest">` after the source panels. It contains:
  - **Status line,** one of:
    - `#digest-next-send`: `Next digest: <Weekday, Month D at HH:MM> (<zone>)`, in the schedule's zone.
    - `#digest-off`: `Digests are off.`
    - `#digest-inactive`: `Not active yet: save to start digests.`
  - **Form** `#digest-form` (`phx-change="validate_digest"`, `phx-submit="save_digest"`), with these fields:
    - `#digest-enabled`: a `<.switch>` labelled "Send me a digest email".
    - `#digest-cadence`: "Cadence", with Daily, Weekdays and Weekly.
    - `#digest-weekday`: "Weekday", Monday to Sunday, shown only for Weekly.
    - `#digest-send-time`: "Send time", a select of the 96 quarter-hour `HH:MM` values.
    - `#digest-time-zone`: "Time zone", a select of the curated list (decision 8) plus `Etc/UTC`, the browser zone and the stored zone. Without a saved schedule, the browser zone is preselected.
    - `#save-digest`: a "Save digest schedule" `<.button>` with `phx-disable-with="Saving..."`.
  - **Feedback.** On save the flash reads `Digest schedule saved.` and the status line updates. On error, field errors show under their fields and the flash reads `Check the digest schedule and save again.` Viewing and editing without saving write nothing.
- **The digest hint under a kind row,** shown when its email is Digest, replaces phase 1's "Digest emails start in a later release." text:
  - schedule enabled or not yet saved: `Sent in your digest.`
  - schedule disabled: `Digests are off, so these show only in the app.`
- Each field fits a 360px viewport.

- [ ] **Step 1: Write the failing tests** (adapted from goodcases' settings tests):
  - Viewing the page creates no schedule row, and the status reads `Not active yet`.
  - The browser zone from connect params (`live(conn, path, connect_params: %{"time_zone" => "Europe/Paris"})`) is preselected. An invalid one falls back to `Etc/UTC`.
  - Editing without saving creates no row.
  - Saving weekly, Friday 16:00, America/Chicago persists it, and the status shows the next Friday at 16:00.
  - An invalid send time submitted by a forged event shows the quarter-hour message under the field and leaves the row unchanged.
  - Turning digests off shows `Digests are off.` and switches the kind hints.
  - Phase 1's "Digest emails start in a later release." text is gone.
- [ ] **Step 2: Run to verify they fail**
- [ ] **Step 3: Implement**
- [ ] **Step 4: Run to verify they pass, then render it.** Screenshot the panel inactive, saved (weekly), off, and with a field error, at 1280px and 360px in both themes.

---

### Task 8: API

**Files:**
- Create: `apps/goodbase_web/lib/goodbase_web/controllers/api/v1/notification_digest_controller.ex`
- Create: `apps/goodbase_web/lib/goodbase_web/schemas/notification_digest_response.ex`, `notification_digest_update_request.ex`
- Modify: `apps/goodbase_web/lib/goodbase_web/router.ex` (next to the other notification routes)
- Test: `apps/goodbase_web/test/goodbase_web/controllers/api/notifications_api_test.exs` (extend)

**Interfaces** (the controller follows `NotificationPreferenceController`):
- `GET /me/notification-digest` → `show`, `access scope: :read, permission: nil`. The response is `{data: {cadence, weekday, send_time ("HH:MM"), time_zone, enabled, next_send_at, active}}`, with every field required.
- `PATCH /me/notification-digest` → `update`, `scope: :write`. Every body field is optional, with `additionalProperties: false`. The response has the same shape as GET. A changeset error is a 422 through `FallbackController`'s existing changeset clause; check its shape matches `ChangesetJSON` and document it with the existing changeset error schema.

- [ ] **Step 1: Write the failing tests**
  - GET of the default returns `active: false` and creates no row.
  - PATCH with only `time_zone` keeps the other fields.
  - PATCH `enabled: false` then `true` works.
  - `Mars/Olympus`, `07:10`, `hourly`, weekday 8 and `enabled: "sometimes"` each give 422.
  - A read-only key gets 403 on PATCH.
  - Both responses pass `assert_schema/3`.
- [ ] **Step 2: Run to verify they fail**
- [ ] **Step 3: Implement**
- [ ] **Step 4: Run to verify they pass**, including the spec-coverage tests.

---

### Task 9: CLI

**Files:**
- Modify: `clients/cli/src/commands/base.rs`, `clients/cli/src/format.rs`, `clients/cli/openapi.json` (generated)
- Create: `clients/cli/help/notification-digest.txt`
- Test: `clients/cli/tests/api.rs`

**Interfaces:**
- `notification-digest` with `get` (the default, `GET /me/notification-digest`) and `set` (`PATCH`, `.body()`), in the style of `notification-preferences`.
- The view prints `Digest: on|off|not active`, then cadence (with the weekday when weekly), send time, time zone, and the next send time in UTC.
- The help gives two examples: one turns digests off, and one sets weekly Friday 16:00 America/Chicago.

- [ ] **Step 1:** Run `just cli spec`. The spec-versus-commands test now fails.
- [ ] **Step 2:** Add the resource, help file, view, and one `tests/api.rs` case per operation.
- [ ] **Step 3:** Run `just cli check`. Expected: PASS.

---

### Task 10: Docs, spec and verification skill

**Files:**
- Modify: `docs/superpowers/specs/2026-12-08-notifications-design.md` (the "Digest emails" bullets and the Digest settings section, to match decisions 2–9)
- Modify: `app/README.md` ("Notifications": drop "Digest emails are not sent yet", and describe the schedule, the default, the digest unsubscribe and the `tz` time zone database)
- Modify: `app/AGENTS.md` ("Notifications": replace the `:digest` rule with how digests are sent, and add that `config :elixir, :time_zone_database` must stay `Tz.TimeZoneDatabase` or another full database)
- Modify: `.claude/skills/verify-goodbase/features/notifications.md` and `features/README.md`

The feature file gets these sub-features:

- `digest-schedule`: inactive, save, the next send shown in the chosen zone, and off.
- `digest-browser-zone`: the zone is prefilled.
- `digest-unsubscribe`: GET is safe, POST turns digests off, and settings shows them off.
- `digest-api`: GET and PATCH with `curl`.

Sending a digest needs the per-minute dispatcher, which runs only where pg_cron exists. Check `select 1 from pg_available_extensions where name = 'pg_cron'` on the verify instance:
- If pg_cron is present, drive a real digest by saving a schedule for the next quarter hour.
- If not, say in Gotchas that sending is proven by the Task 5 tests and not driven in the browser.

Take the digest unsubscribe link only from a real digest email in `/dev/mailbox`. The skill forbids reaching state through `mix run`, so when no digest can be sent, the file says the digest unsubscribe is proven by the Task 6 tests.

- [ ] **Step 1:** Write the docs and sync the spec.
- [ ] **Step 2:** Drive the feature file end to end with the verify-goodbase skill, and fix the file or the code where they disagree.

---

### Task 11: Final gate

- [ ] Run `mix precommit` from `app/`. Expected: PASS (format, credo, doctor, sobelow, dialyzer, both test suites). If `router.ex` lines moved above the unsubscribe pipeline, refresh `.sobelow-skips` as its comment says.
- [ ] Run `just cli check`. Expected: PASS.
- [ ] Run `mix ecto.rollback -n 2 && mix ecto.migrate` on the dev database.
- [ ] Re-read Review Focus and confirm each pinned test exists and passes.
