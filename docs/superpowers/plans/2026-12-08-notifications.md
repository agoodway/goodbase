# Notifications Phase 1 Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Give goodbase notifications: a kind catalog that user apps extend, a `notify` call, an in-app inbox with a live bell, immediate email with one-click unsubscribe, a per-account settings page where each user picks the delivery of every kind, and the API and CLI for all of it.

**Architecture:** A new `GoodBase.Notifications` context in `apps/goodbase`, modelled on goodcases' `GC.Notifications` but written fresh. Kinds come from source modules (a behaviour, like permission features) listed in config. `notify/4` inserts rows and enqueues one PgFlow `DeliverJob` in the caller's transaction. The job broadcasts on PubSub and sends the immediate emails. Content is rendered by the kind's source each time a notification is read. `apps/goodbase_web` adds the bell, the inbox and settings pages, the unsubscribe page, and the API controllers. `clients/cli` gets a `notifications` resource.

**Tech Stack:** Elixir, Ecto, PostgreSQL, PgFlow, Swoosh, Phoenix 1.8 LiveView, Phoenix.PubSub, Phoenix.Token, LiveFilter, open_api_spex, ExUnit, `Phoenix.LiveViewTest`, Rust (CLI).

**Spec:** `docs/superpowers/specs/2026-12-08-notifications-design.md`. Read it first. Phase 1 is everything in it except the digest (the "Digest emails" and digest schedule bullets, the Digest settings section, and the `/me/notification-digest` operations). The behaviour reference is goodcases (`git clone https://github.com/agoodway/goodcases`): `app/lib/goodcases/notifications.ex`, `notifications/catalog.ex`, `notifications/emails.ex`, `notifications/sweep.ex`, `notifications/retention.ex`, the migrations `20261019100000_create_notifications.exs`, `20261019100001_create_notification_preferences.exs` and `20261019100006_compile_notification_jobs.exs`, `lib/goodcases_web/notification_hook.ex`, `components/notification_bell.ex`, `live/notification_live.ex`, `live/notification_settings_live.ex`, and `openspec/specs/notification-*/spec.md`. Take behaviour from it, not code that mentions cases, tasks, teams, practices, organization users, bots, approvals, impersonation, audit, templates or PHI.

## Global Constraints

- All Elixir paths are under `app/`. Run `mix` from `app/` and `just` from the repo root.
- `apps/goodbase` and `apps/goodbase_web` are upstream apps: nothing product-specific, and no dependency on a user app. `apps/goodbase` names no `GoodBaseWeb` module in code; the web side is reached through the configured `links` module (Task 6).
- Channels are exactly `in_app` (`immediate | off`) and `email` (`immediate | digest | off`). `digest` is accepted and stored in phase 1; nothing sends digests yet.
- Kind names follow permission names: `"<source key>:<name>"`, lowercase letters, digits and `_` on each side.
- A kind name outside the catalog raises `ArgumentError` with `unknown notification kind "<name>"`, in `notify/4` and in the preference functions. API and form input with an unknown kind is a 422 or a form error, never a raise: validate it before calling the context.
- Notification failures never break the caller's action through a raise in a job. `notify/4` returns `{:ok, count}`. Database errors raise and roll back the caller's transaction, which is what the caller wants.
- Telemetry and logs carry ids, kind names and counts only. No email addresses, no `params`.
- Follow `DESIGN.md` and `app/AGENTS.md`. Build controls from the shared components (`<.button>`, `<.menu>`, `<.popover>`, `<.switch>`, `<.choice_group>`, `<.check_option>`, `<.status_badge>`, `<.table>`/`<.list>`, `<.empty_state>`, `<.notice>`, `<.panel>`, `<.header>`). Sentence-case labels.
- Re-read every file before modifying it. Other threads may be changing it.
- Do not commit. The owner commits.
- Finish with `mix precommit` and `just cli check` passing.

## Review Focus

- **The caller rolls back:** a `notify/4` inside a transaction that later fails leaves no rows and no queued job. Pinned in Task 4.
- **A recipient lost access between creation and sending:** removed from the account, or the kind's permission was taken away. The email is skipped as `ineligible` and never sent. A removed member's rows are gone. Pinned in Tasks 6 and 7.
- **An unsubscribe token for one user or kind is used for another:** impossible because the token binds user, account and kind. A tampered or expired token shows an error page and changes nothing. A GET never changes anything. Pinned in Task 9.
- **One user's notification id is used with another user's credentials** (mark read, inbox cursor, bell event): ignored or 404, never marked. Pinned in Tasks 5 and 13.
- **A kind removed from the catalog** (a user app dropped a source): its rows are hidden from the inbox, its preferences are ignored, and nothing raises while rendering. Pinned in Tasks 5 and 7.
- **A preference change after creation** does not change rows already created. Pinned in Task 4.

---

### Task 1: Kind catalog

**Files:**
- Create: `apps/goodbase/lib/goodbase/notifications/kind.ex`, `source.ex`, `catalog.ex`, `sources/members.ex` (under `apps/goodbase/lib/goodbase/notifications/`)
- Create: `apps/goodbase/test/support/fixtures/notifications_fixtures.ex`
- Modify: `config/config.exs`, `apps/goodbase/lib/goodbase/application.ex`, `apps/goodbase/test/test_helper.exs`, `apps/goodbase_web/test/test_helper.exs`
- Test: `apps/goodbase/test/goodbase/notifications/catalog_test.exs`

**Interfaces:**
- Produces: `%GoodBase.Notifications.Kind{name, label, description, defaults, permission}`. `name`, `label`, `description` and `defaults` (`%{in_app: :immediate | :off, email: :immediate | :digest | :off}`) are enforced. `permission` is a catalog permission name or `nil` (the default).
- Produces: behaviour `GoodBase.Notifications.Source`:
  - `key() :: String.t()` and `name() :: String.t()` (the group heading on the settings page)
  - `kinds() :: [Kind.t()]`
  - `render(Notification.t(), Scope.t()) :: %{title: String.t(), body: String.t() | nil, path: String.t() | nil}`. The scope is the reader's, loaded for the notification's account. `path` is `nil` when the reader can no longer open the subject. It must not raise on `params` written by an older version of the source: fall back to a generic title.
  - optional `render_email(Notification.t(), Scope.t()) :: %{subject: String.t(), text: String.t()}`
- Produces: `GoodBase.Notifications.Catalog`, the same shape as `GoodBase.Authorization.Catalog`:
  - `sources() :: [module()]`, the upstream sources followed by `Application.get_env(:goodbase, GoodBase.Notifications)[:sources]`, read on each call
  - `grouped() :: [{module(), [Kind.t()]}]`
  - `all() :: [Kind.t()]`, `names() :: MapSet.t(String.t())`, `kind?(term()) :: boolean()`
  - `fetch!(String.t()) :: Kind.t()`, which raises `ArgumentError` with `unknown notification kind "<name>"`
  - `source_for(String.t()) :: module() | nil`
  - `channels() :: [:in_app, :email]`, `deliveries(channel) :: [atom()]`
  - `validate!() :: :ok`
- Produces: `GoodBase.Notifications.Sources.Members` (key `"members"`, name `"Members"`) with the three kinds in the spec table. Labels and descriptions:
  - `members:added` "You were added to an account" / "Someone added you to this account." / no permission / `%{in_app: :immediate, email: :off}`
  - `members:roles_changed` "Your roles changed" / "Someone changed which roles you hold in this account." / no permission / `%{in_app: :immediate, email: :digest}`
  - `members:joined` "Someone joined the account" / "A user was added to this account." / `"members:invite"` / `%{in_app: :immediate, email: :digest}`
- Produces (test only): `GoodBase.NotificationsFixtures.FixtureSource` (key `"fixture"`, name `"Fixture"`) with `fixture:ping` (no permission, `%{in_app: :immediate, email: :immediate}`) and `fixture:restricted_ping` (permission `"fixture:restricted"`, `%{in_app: :immediate, email: :immediate}`). Its `render/2` returns `title: "Ping #{params["n"]}"`, `body: nil`, and `path: "/dashboard/accounts/#{account.slug}"`. The test helpers append it to the config the same way they append `FixtureFeature`.

- [ ] **Step 1: Write the failing tests**

```elixir
defmodule GoodBase.Notifications.CatalogTest do
  use ExUnit.Case, async: false
  alias GoodBase.Notifications.Catalog
  alias GoodBase.Notifications.Sources.Members
  alias GoodBase.NotificationsFixtures.FixtureSource

  test "grouped/0 lists upstream sources, then configured ones" do
    assert [{Members, members}, {FixtureSource, _}] = Catalog.grouped()
    assert Enum.map(members, & &1.name) == ["members:added", "members:roles_changed", "members:joined"]
  end

  test "fetch!/1 raises for a kind outside the catalog" do
    assert Catalog.fetch!("fixture:ping").defaults == %{in_app: :immediate, email: :immediate}
    assert_raise ArgumentError, ~s(unknown notification kind "fixture:pong"), fn ->
      Catalog.fetch!("fixture:pong")
    end
  end

  describe "validate!/0" do
    # with_sources/2 swaps the :sources config and restores it in on_exit.
    test "accepts the configured catalog", do: assert(Catalog.validate!() == :ok)
    test "rejects a duplicate name"
    test "rejects a name without the source's prefix"      # key "billing", kind "invoices:due"
    test "rejects a module that is not a source"           # String
    test "rejects an upstream source listed in config"     # Members
    test "rejects a permission outside the permission catalog"  # "billing:nope"
    test "rejects a default the channel does not allow"    # in_app: :digest
  end
end
```

Write each `rejects` test with a module defined in the test file and `assert_raise ArgumentError`.

- [ ] **Step 2: Run to verify they fail**

Run: `mix test apps/goodbase/test/goodbase/notifications/catalog_test.exs`
Expected: FAIL, `GoodBase.Notifications.Catalog` is not available.

- [ ] **Step 3: Implement**

`config/config.exs`, next to the authorization config:

```elixir
# Notification kinds: a user app lists its own GoodBase.Notifications.Source
# modules here. The upstream sources are always included first.
config :goodbase, GoodBase.Notifications,
  sources: [],
  retention_days: 90,
  links: GoodBaseWeb.NotificationLinks
```

(`links` is a module name in config, not a compile-time reference. Task 6 defines the behaviour and Task 9 the module.)

`GoodBase.Application.start/2` calls `GoodBase.Notifications.Catalog.validate!()` right after the authorization catalog's `validate!()`, because the permission check depends on it. `Members.render/2` is written in Task 8. Until then it returns `%{title: kind.label, body: nil, path: nil}`.

- [ ] **Step 4: Run to verify they pass**

Run: `mix test apps/goodbase/test/goodbase/notifications/catalog_test.exs`
Expected: PASS.

---

### Task 2: Tables, schemas and job registration

**Files:**
- Create: `apps/goodbase/priv/repo/migrations/<ts>_create_notifications.exs` (generate the name with `mix ecto.gen.migration create_notifications`)
- Create: `apps/goodbase/priv/repo/migrations/<ts>_compile_notification_jobs.exs`
- Create: `apps/goodbase/lib/goodbase/notifications/notification.ex`, `preference.ex`
- Create: `apps/goodbase/lib/goodbase/notifications/deliver_job.ex`, `sweep_job.ex`, `retention_job.ex`, each a stub whose `perform` calls a `run/1` that returns `%{}` (Tasks 6 and 7 fill them)
- Modify: `config/runtime.exs` (PgFlow `jobs:`)
- Test: `apps/goodbase/test/goodbase/notifications/schema_test.exs`

**Interfaces:**
- `notifications`: `id` (binary_id), `account_id` (FK, delete_all), `user_id` (FK, delete_all), `kind` text, `subject_type` text null, `subject_id` text null, `params` jsonb not null default `{}`, `actor_user_id` (FK users, nilify_all) null, `dedupe_key` text null, `in_app` text, `email` text, `read_at`, `email_attempts` int default 0, `email_lease_until`, `email_sent_at`, `email_failed_at`, `email_skipped_at`, `email_skip_reason` text, `digest_sent_at`, `inserted_at` default `now()`. All timestamps `utc_datetime_usec`.
- Check constraints, copied from goodcases' `create_notifications` with these names and changes:
  - `notifications_kind_check`: `kind ~ '^[a-z][a-z0-9_]{0,62}:[a-z][a-z0-9_]{0,62}$'`
  - `notifications_in_app_check`, `notifications_email_check`, `notifications_deliveries_check` (`in_app <> 'off' OR email <> 'off'`)
  - `notifications_email_attempts_check` (0 to 5), `notifications_email_skip_reason_check` (`unconfirmed_email`, `ineligible`, `expired`, `email_disabled`), `notifications_email_skipped_has_reason`, `notifications_email_terminal_exclusive`, `notifications_immediate_email_markers`, `notifications_digest_sent_check`
  - `notifications_subject_pair`: `(subject_type IS NULL) = (subject_id IS NULL)`
  - `notifications_dedupe_key_check`: `dedupe_key IS NULL OR char_length(dedupe_key) BETWEEN 1 AND 255`
- Indexes: unique `(account_id, user_id, kind, dedupe_key) WHERE dedupe_key IS NOT NULL`. `notifications_inbox_index` on `(account_id, user_id, inserted_at DESC, id DESC) WHERE in_app = 'immediate'`. `notifications_unread_index` on `(account_id, user_id) WHERE in_app = 'immediate' AND read_at IS NULL`. `notifications_digest_pending_index` and `notifications_email_pending_index` as in goodcases. Plain indexes on `inserted_at`, `user_id` and `actor_user_id`.
- `notification_preferences`: as goodcases (`account_id`, `user_id`, `kind`, `channel`, `delivery`, timestamps) with the same channel and delivery checks, the kind check above, unique `(account_id, user_id, kind, channel)`, and an index on `user_id`.
- `GoodBase.Notifications.Notification`: schema with `Ecto.Enum` for `in_app`, `email` and `email_skip_reason`, and `belongs_to` for `account`, `user` and `actor_user`. Nothing is cast: rows are written by the context only.
- `GoodBase.Notifications.Preference`: schema and a `changeset/2` that validates channel and delivery against `Catalog.deliveries/1` (the kind is validated by the context).
- Jobs (queue names are the flow slugs):
  - `DeliverJob`: `queue: :notification_deliver, max_attempts: 5, base_delay: 30, timeout: 120`
  - `SweepJob`: `queue: :notification_sweep, max_attempts: 1, timeout: 120, cron: "* * * * *"`
  - `RetentionJob`: `queue: :notification_retention, max_attempts: 1, timeout: 300, cron: "15 3 * * *"`
- The compile migration follows goodcases' `CompileNotificationJobs`. It calls `pgflow.create_flow`, `add_step` and `flow_type = 'job'` for each job. The two cron schedules and a 7-day `prune_data_older_than` are installed only when `pg_cron` exists. Its `down` reverses all of it. Start from `mix pgflow.gen.job_migration GoodBase.Notifications.DeliverJob` output for the SQL shape.
- `config/runtime.exs`: `jobs: [GoodBase.Notifications.DeliverJob, GoodBase.Notifications.SweepJob, GoodBase.Notifications.RetentionJob]`.

- [ ] **Step 1: Write the failing tests**

Insert rows with `Repo.insert_all` and assert the database rejects each bad shape: both channels `off`, `email_sent_at` on a digest row, a subject type without an id, a kind without a prefix, and a second row with the same non-null dedupe key. Assert two rows with a `nil` dedupe key are accepted. Assert `PgFlow.enqueue(GoodBase.Notifications.DeliverJob, %{"ids" => []})` returns `{:ok, _}`, which proves the flow is compiled in the test database.

- [ ] **Step 2: Run to verify they fail**

Run: `mix test apps/goodbase/test/goodbase/notifications/schema_test.exs`
Expected: FAIL, the table does not exist.

- [ ] **Step 3: Write the migrations, schemas and job stubs, then migrate**

Run: `mix ecto.migrate && MIX_ENV=test mix ecto.migrate`

- [ ] **Step 4: Run to verify they pass, and that the migration rolls back**

Run: `mix test apps/goodbase/test/goodbase/notifications/schema_test.exs`
Expected: PASS.
Run: `mix ecto.rollback -n 2 && mix ecto.migrate`
Expected: both succeed.

---

### Task 3: Preferences

**Files:**
- Create: `apps/goodbase/lib/goodbase/notifications.ex`
- Test: `apps/goodbase/test/goodbase/notifications/preferences_test.exs`

**Interfaces:**
- `preferences(Scope.t()) :: [%{kind: Kind.t(), allowed: boolean(), in_app: entry, email: entry}]` where `entry` is `%{delivery: atom(), source: :default | :override}`. It covers every catalog kind in `grouped/0` order. `allowed` is true when the kind has no permission, or when `scope.permissions` holds it. The scope must have an account. Stored rows for kinds outside the catalog are ignored.
- `update_preferences(Scope.t(), [%{kind: String.t(), channel: atom() | String.t(), delivery: atom() | String.t() | nil}]) :: {:ok, preferences} | {:error, {:invalid, [%{index: integer(), field: atom(), message: String.t()}]}}`. It applies all entries in one transaction or none. A `nil` delivery deletes the override. An unknown kind, channel or delivery is `{:error, {:invalid, ...}}`, not a raise, because this function backs the API and the page. Re-resolve membership inside the transaction with `Authorization.resolve/2`: a non-member is `{:error, :unauthorized}`. Overrides for kinds the user is not allowed are stored (goodcases "Overrides for kinds the roles do not allow").
- `reset_kind(Scope.t(), String.t()) :: {:ok, preferences} | {:error, ...}` deletes both overrides of one kind.
- `effective_deliveries(account_id, user_ids, Kind.t()) :: %{user_id => %{in_app: atom(), email: atom()}}` is used by `notify/4`. It makes one query for all users.

- [ ] **Step 1: Write the failing tests**

Cover these cases. A member with no rows gets every default as `:default`. Overriding `fixture:ping` email to `:off` shows `:off` as `:override` and leaves the other kinds on their defaults. A batch with one bad entry (`in_app: :digest`) changes nothing and reports index 1. A `nil` delivery restores the default. A member without `fixture:restricted` sees `fixture:restricted_ping` with `allowed: false` and can still override it. A non-member is unauthorized. A stored row with kind `"gone:kind"` (inserted directly) does not appear and does not raise.

- [ ] **Step 2: Run to verify they fail**

Run: `mix test apps/goodbase/test/goodbase/notifications/preferences_test.exs`
Expected: FAIL.

- [ ] **Step 3: Implement**

- [ ] **Step 4: Run to verify they pass**

Expected: PASS.

---

### Task 4: `notify/4`

**Files:**
- Modify: `apps/goodbase/lib/goodbase/notifications.ex`
- Modify: `apps/goodbase/lib/goodbase/authorization.ex` (one query function)
- Test: `apps/goodbase/test/goodbase/notifications/notify_test.exs`

**Interfaces:**
- `notify(account_id, kind_name, user_ids, opts) :: {:ok, non_neg_integer()}`. Options are `subject: {type, id}`, `params: map` (JSON-encodable, string keys), `actor_user_id`, and `dedupe_key`. It raises for an unknown kind or an option it does not know.
- `Authorization.member_user_ids(account_id, user_ids, permission | nil) :: MapSet.t(String.t())` returns the subset of `user_ids` who are members of the account and, when `permission` is not nil, hold it (an Owner holder always does). It is one query, which `notify/4` calls once per call.
- Steps inside `notify/4`, all in `Repo.transaction/1` (it nests in the caller's):
  1. Drop `actor_user_id`, dedupe the list, then keep `member_user_ids(...)`.
  2. `effective_deliveries/3`. Drop users whose deliveries are both `off`.
  3. `Repo.insert_all` with `on_conflict: :nothing` on the dedupe index (`conflict_target: {:unsafe_fragment, "(account_id, user_id, kind, dedupe_key) WHERE dedupe_key IS NOT NULL"}`) and `returning: [:id]`.
  4. When any rows were inserted, `PgFlow.enqueue(DeliverJob, %{"ids" => ids})`. An `{:error, _}` from enqueue raises, so the caller's transaction rolls back instead of leaving rows that are never delivered. The sweep (Task 6) covers a job that is enqueued and then lost.
  5. `:telemetry.execute([:goodbase, :notifications, :notify, :stop], %{count: n}, %{account_id: id, kind: name})`.

- [ ] **Step 1: Write the failing tests**

Each test sets up its own users in one account with `fixture:ping`:

- It notifies two members and returns `{:ok, 2}`, and each row's `in_app` and `email` match that user's preferences.
- The actor, a user of another account and an unknown user id are skipped, so the count covers only the real recipients.
- `fixture:restricted_ping` reaches the Owner holder and a holder of a custom role with `fixture:restricted`, and skips a plain Member.
- A user with both channels off for the kind gets no row.
- The same `dedupe_key` twice creates one row, and the second call returns `{:ok, 0}`. Two calls without a key create two rows.
- **Rollback:** `Repo.transaction(fn -> notify(...); Repo.rollback(:boom) end)` leaves no `notifications` rows and no `pgflow.runs` row for `notification_deliver`.
- **Fixed at creation:** notify, then change the preference. The existing row keeps its old `email`.
- An unknown kind raises `ArgumentError`.
- A `[:goodbase, :notifications, :notify, :stop]` event arrives with the count, and its metadata holds no `params`.

- [ ] **Step 2: Run to verify they fail**

Run: `mix test apps/goodbase/test/goodbase/notifications/notify_test.exs`
Expected: FAIL.

- [ ] **Step 3: Implement**

- [ ] **Step 4: Run to verify they pass**

Expected: PASS.

---

### Task 5: Inbox reads, mark read and rendering

**Files:**
- Modify: `apps/goodbase/lib/goodbase/notifications.ex`
- Test: `apps/goodbase/test/goodbase/notifications/inbox_test.exs`

**Interfaces:**
- `list_notifications(Scope.t(), opts) :: {:ok, [item]} | {:error, :not_found | {:invalid, field}}`. Options are `unread: boolean`, `kind: String.t()`, `limit: 1..500` (default 100), and `after: id`. Each `item` is `%{notification: Notification.t(), kind: Kind.t(), rendered: %{title, body, path}}`. The list holds the caller's rows in the scope's account with `in_app = :immediate`, inside retention, and of a kind in the catalog, newest first with ties broken by id. An `after` that is not in that set is `{:error, :not_found}`. An unknown `kind` filter is `{:error, {:invalid, :kind}}`.
- `unread_count(Scope.t()) :: non_neg_integer()` applies the same limits.
- `mark_read(Scope.t(), %{ids: [id]} | %{all: true}) :: {:ok, non_neg_integer()}` marks only the caller's unread, listable rows and ignores other ids. It accepts 1 to 500 ids; outside that range is `{:error, {:invalid, :ids}}`. After commit it broadcasts `{:notifications_marked, selection}` on the user's topic so other tabs update.
- `render(Notification.t(), Scope.t()) :: %{title, body, path}` calls the kind's source. When the source raises, it logs the notification id and kind and returns `%{title: kind.label, body: nil, path: nil}`, so one bad row cannot break the inbox.
- `topic(account_id, user_id) :: String.t()` returns `"notifications:<account_id>:<user_id>"`. `subscribe(Scope.t()) :: :ok` subscribes to it.
- `retention_days/0` reads the config. `live_since(now)` returns the cutoff that every read applies.

- [ ] **Step 1: Write the failing tests**

- It lists newest first and pages with `after`, and an equal `inserted_at` is ordered by id.
- `unread: true` and `kind:` filter the list, and an unknown kind is invalid.
- Another user's id as `after` returns `{:error, :not_found}`.
- An `in_app: :off` row, a row older than `retention_days`, and a `"gone:kind"` row do not appear and are not counted.
- `mark_read` with another user's id returns `{:ok, 0}` and leaves that row unread.
- `mark_read(%{all: true})` returns the count and leaves `unread_count` at 0.
- A source whose `render/2` raises produces the fallback title.
- `mark_read` broadcasts on the topic.

- [ ] **Step 2: Run to verify they fail**

- [ ] **Step 3: Implement**

- [ ] **Step 4: Run to verify they pass**

---

### Task 6: Delivery job, immediate email and the sweep

**Files:**
- Create: `apps/goodbase/lib/goodbase/notifications/links.ex` (behaviour), `emails.ex`, `sweep.ex`
- Modify: `deliver_job.ex`, `sweep_job.ex`
- Test: `apps/goodbase/test/goodbase/notifications/emails_test.exs`, `sweep_test.exs`
- Create (test only): `GoodBase.NotificationsFixtures.TestLinks`, which returns fixed `https://example.test/...` URLs. Set it as `links:` in both test helpers.

**Interfaces:**
- `GoodBase.Notifications.Links` callbacks: `url(path :: String.t()) :: String.t()` (makes a path absolute), `settings_url(Account.t()) :: String.t()`, and `unsubscribe_url(user_id, account_id, kind_name) :: String.t()`.
- `DeliverJob.run(%{"ids" => ids})`, for each id:
  1. Loads the row with its account and user. A missing row (retention or removal deleted it) is skipped.
  2. When `in_app = :immediate` and the row is unread, it broadcasts `{:notification, id}` on the user's topic. It always does this before the email, and a retried job may broadcast twice: the bell recounts, so a duplicate is harmless.
  3. When `email = :immediate`, it calls `Emails.deliver(id)`.
  It returns `%{"sent" => n, "skipped" => n}` and raises only when `Emails.deliver/1` returns `{:error, :send_failed}`, so PgFlow retries. The per-row attempt budget bounds provider calls across retries.
- `Emails.deliver(id) :: {:ok, :sent | :skipped | :already_done} | {:error, :send_failed}` follows goodcases' `Emails.deliver/1`. It takes a lease (`email_lease_until = now + 120s`) with `UPDATE ... WHERE` no terminal marker, lease free and `email_attempts < 5`, and returns `:already_done` otherwise. Before calling the provider it checks:
  - the user's `confirmed_at` is nil → skipped `:unconfirmed_email`
  - the row is older than 24 hours → skipped `:expired`
  - `config :goodbase, GoodBase.Notifications, email_enabled: false` → skipped `:email_disabled` (default `true`, and tests set it per test where needed)
  - `Authorization.load_scope(Scope.for_user(user), account)` fails, the kind left the catalog, or the kind's permission is no longer held → skipped `:ineligible`
  Otherwise it increments `email_attempts`, builds the email, and sends it with `GoodBase.Mailer.deliver/1`. On success it sets `email_sent_at`. On failure it clears the lease and returns `{:error, :send_failed}`, or sets `email_failed_at` once attempts reach 5. It emits `[:goodbase, :notifications, :email, :stop]` with `%{account_id, kind, outcome}`.
- The email: from `Mailer.default_from()`, to the user's email. Subject and text come from `render_email/2` when the source defines it, else subject = title and text = title, body and `links.url(path)` when there is a path. The text footer reads `You get this email because of your notification settings in <account name>.`, followed by `Change them: <settings_url>` and `Stop these emails: <unsubscribe_url>`. Headers are `List-Unsubscribe: <unsubscribe_url>` and `List-Unsubscribe-Post: List-Unsubscribe=One-Click`. Phase 1 sends text only, as `UserNotifier` does.
- `Sweep.run/0` (from `SweepJob`) follows goodcases' immediate-email recovery. For rows with `email = :immediate`, no terminal marker, older than 600 s, fewer than 5 attempts and no live lease, it enqueues `DeliverJob` again, at most 500 per run. It marks rows that have used 5 attempts with a free lease as failed. One run at a time, using `pg_try_advisory_lock(hashtext('notification_sweep'))` on a checked-out connection (goodcases' `RunLock`). It logs counts only.

- [ ] **Step 1: Write the failing tests**

Use `Swoosh.TestAssertions`.

- A confirmed member's `fixture:ping` row is sent once. The email has the title, the footer links and both headers. `email_sent_at` is set, and a second `deliver/1` returns `:already_done` and sends nothing.
- An unconfirmed user is skipped with `:unconfirmed_email` and no email is sent.
- **Lost access:** a member removed after `notify` is skipped `:ineligible` (the row may already be gone after Task 7, so assert no email either way). A member whose custom role lost `fixture:restricted` after `notify` of `fixture:restricted_ping` is skipped `:ineligible`, and the row stays listable in the inbox.
- A mailer that fails (swap the adapter for one that returns `{:error, :boom}`) leaves `email_attempts` at 1 and the lease clear. Five failures set `email_failed_at`.
- `DeliverJob.run/1` broadcasts `{:notification, id}` to a subscriber for an `in_app` row, and does not for an `in_app: :off` row.
- The sweep re-enqueues an 11-minute-old unsent row, skips a 5-minute-old one, and marks an exhausted one failed.

- [ ] **Step 2: Run to verify they fail**

- [ ] **Step 3: Implement**

- [ ] **Step 4: Run to verify they pass**

---

### Task 7: Retention and member removal

**Files:**
- Create: `apps/goodbase/lib/goodbase/notifications/retention.ex`
- Modify: `retention_job.ex`, `apps/goodbase/lib/goodbase/accounts.ex` (`delete_account_member/2`)
- Test: `apps/goodbase/test/goodbase/notifications/retention_test.exs`, and a case in `apps/goodbase/test/goodbase/accounts_test.exs`

**Interfaces:**
- `Notifications.delete_member_data(account_id, user_id) :: :ok` deletes the user's notifications and preferences in the account. `delete_account_member/2` calls it inside its `change_permissions` transaction, after `Repo.delete(target)`.
- `Retention.run/0` deletes, in batches of 1,000, notifications older than `retention_days` and rows and preferences whose kind is not in `Catalog.names()`. It returns `%{"deleted" => n}`.

- [ ] **Step 1: Write the failing tests**

- Removing a member deletes their notifications and preferences in that account only. Their rows in a second account stay.
- `Retention.run/0` deletes a 91-day-old row and keeps an 89-day-old one.
- It deletes a `"gone:kind"` row and a `"gone:kind"` preference.

- [ ] **Step 2: Run to verify they fail**

- [ ] **Step 3: Implement**

- [ ] **Step 4: Run to verify they pass**

---

### Task 8: Upstream kinds wired into members and roles

**Files:**
- Modify: `apps/goodbase/lib/goodbase/notifications/sources/members.ex` (real `render/2`)
- Modify: `apps/goodbase/lib/goodbase/accounts.ex` (`invite_user_to_account/3`)
- Modify: `apps/goodbase/lib/goodbase/authorization.ex` (`set_member_roles/3`)
- Test: `apps/goodbase/test/goodbase/notifications/members_source_test.exs`

**Interfaces:**
- In `invite_user_to_account/3`, inside the transaction, after the roles are assigned:
  - `notify(account_id, "members:added", [user.id], subject: {"account_user", account_user.id}, actor_user_id: scope.user.id, dedupe_key: "added:#{account_user.id}")`
  - `notify(account_id, "members:joined", other_member_user_ids, subject: {"account_user", account_user.id}, params: %{"email" => user.email}, actor_user_id: scope.user.id, dedupe_key: "joined:#{account_user.id}")`. `other_member_user_ids` is every member except the new one. `notify` does the permission filtering.
  - The existing `deliver_account_user_added_notification` call in `AccountUserFormComponent` stays unchanged.
- In `set_member_roles/3`, only when `added ++ removed` is not empty: `notify(account_id, "members:roles_changed", [target.user_id], subject: {"account_user", target.id}, params: %{"roles" => names of the new role set}, actor_user_id: scope.user.id)`. There is no dedupe key, because each change is its own event.
- `Members.render/2`:
  - `members:added` → title `"You were added to #{account.name}"`, path the account dashboard
  - `members:roles_changed` → title `"Your roles changed"`, body `"You now hold: Admin, Billing."` (or `"You now hold no roles."`), path the account dashboard
  - `members:joined` → title `"#{params["email"]} joined #{account.name}"`, path the Users page when `Authorization.can?(scope, "members:view")`, else `nil`
  - Missing params fall back to the kind label.
  - Paths use `account.slug` and are plain strings (`"/dashboard/accounts/#{slug}/users"`), because `apps/goodbase` has no verified routes.

- [ ] **Step 1: Write the failing tests**

- Inviting a user as an Admin creates `members:added` for the new user, `members:joined` for the other Owner and Admin holders and not for a plain Member or the inviter, and no notification at all when the invite fails (for example, already a member).
- Changing roles notifies the target with the new role names. Saving the same set notifies no one. An admin changing their own roles is not notified (they are the actor).
- Each render produces the expected title and path. `members:joined` has no path for a reader without `members:view`.

- [ ] **Step 2: Run to verify they fail**

- [ ] **Step 3: Implement**

- [ ] **Step 4: Run to verify they pass, then run the whole goodbase suite**

Run: `mix test apps/goodbase`
Expected: PASS. Existing member and role tests still pass unchanged.

---

### Task 9: Links module and the unsubscribe page

**Files:**
- Create: `apps/goodbase_web/lib/goodbase_web/notification_links.ex`
- Create: `apps/goodbase_web/lib/goodbase_web/controllers/notification_unsubscribe_controller.ex`, `notification_unsubscribe_html.ex`, `notification_unsubscribe_html/show.html.heex`
- Modify: `apps/goodbase_web/lib/goodbase_web/router.ex`
- Modify: `apps/goodbase/lib/goodbase/notifications.ex` (`unsubscribe/3`)
- Test: `apps/goodbase_web/test/goodbase_web/controllers/notification_unsubscribe_controller_test.exs`

**Interfaces:**
- `GoodBaseWeb.NotificationLinks` implements `GoodBase.Notifications.Links` with `url/1` on `GoodBaseWeb.Endpoint`. `settings_url/1` returns `url(~p"/dashboard/accounts/#{account.slug}/settings/notifications")`. `unsubscribe_url/3` returns `url(~p"/notifications/unsubscribe/#{token}")`, where `token = Phoenix.Token.sign(GoodBaseWeb.Endpoint, "notification unsubscribe", %{"u" => user_id, "a" => account_id, "k" => kind})`. Tokens are verified with `max_age: 365 days`.
- `Notifications.unsubscribe(user_id, account_id, kind) :: :ok | {:error, :not_found}` sets that kind's email override to `:off` for a current member. A non-member or a kind outside the catalog is `:not_found`. It takes no scope, because the signed token is the proof.
- Routes, in a new `pipeline :unsubscribe` with `accepts ["html"]`, `put_root_layout`, `put_secure_browser_headers` and `fetch_session`, and no `protect_from_forgery`: a mail client's one-click POST carries no CSRF token, and the signed token in the path is what authorizes it.
  - `GET /notifications/unsubscribe/:token` verifies the token and shows the kind label, the account name and an Unsubscribe button (a form that POSTs to the same path). It changes nothing.
  - `POST /notifications/unsubscribe/:token` verifies the token, calls `unsubscribe/3`, and shows "You won't get these emails any more." with a link to the settings URL.
  - A bad, expired or stale token on either verb shows "This link has expired. Change your notification settings from the dashboard." with status 400 and changes nothing.
- The page uses `<Layouts.app>` and the shared components.

- [ ] **Step 1: Write the failing tests**

- GET with a valid token returns 200 with the button and leaves preferences unchanged.
- POST sets that user's email override for that kind in that account to `off` and leaves other kinds and accounts alone.
- POST with a token for user A cannot change user B: tampering with the token fails verification, so assert a 400.
- An expired token (sign with `signed_at` older than a year) returns 400.
- A token for a removed member returns the expired page.

- [ ] **Step 2: Run to verify they fail**

- [ ] **Step 3: Implement**

- [ ] **Step 4: Run to verify they pass**

---

### Task 10: Live bell in the dashboard header

**Files:**
- Create: `apps/goodbase_web/lib/goodbase_web/notification_hook.ex`
- Create: `apps/goodbase_web/lib/goodbase_web/components/notification_bell.ex` (a LiveComponent, `GoodBaseWeb.NotificationBell`)
- Create: `apps/goodbase_web/lib/goodbase_web/components/notifications.ex` (function components shared by the bell and the inbox: `notification_item/1`)
- Modify: `apps/goodbase_web/lib/goodbase_web/user_auth.ex` (`:load_account_context` attaches the hook)
- Modify: `apps/goodbase_web/lib/goodbase_web/components/layouts/dashboard.html.heex`
- Test: `apps/goodbase_web/test/goodbase_web/live/notification_bell_test.exs`

**Interfaces:**
- `GoodBaseWeb.NotificationHook.attach(socket, scope)` is called at the end of a successful `:load_account_context`. On a connected mount it calls `Notifications.subscribe(scope)` and attaches a halting `:handle_info` hook for `{:notification, id}` and `{:notifications_marked, selection}`. Each message triggers `send_update(GoodBaseWeb.NotificationBell, id: "notification-bell", event: :changed)`. If the LiveView exports `handle_notification(message, socket)`, the hook calls it too, so the inbox page can react (goodcases' `NotificationHook`, simplified).
- The layout renders `<.live_component :if={assigns[:current_account]} module={GoodBaseWeb.NotificationBell} id="notification-bell" current_scope={@current_scope} />` left of `<.theme_toggle />`.
- `NotificationBell`:
  - A ghost icon `<.button>` with `hero-bell` and `aria-label="Notifications, N unread"`, and a count badge that shows `99+` above 99 and is hidden at 0. It opens a `<.popover>` (`notification-bell-panel`).
  - On open it loads the 10 newest notifications with `list_notifications(scope, limit: 10)`.
  - The panel lists `notification_item/1` rows, each with a "Mark read" control when unread, plus "Mark all read" and "View all", which links to the inbox page.
  - An item with a path is a link. Following it marks that notification read: the link targets `/dashboard/accounts/:slug/notifications/:id/open`, a route handled by the inbox LiveView, which marks it read and `push_navigate`s to the rendered path. That way the mark happens on the server and a live navigation cannot drop it, as in goodcases.
  - Its events re-check through the context, so another user's id marks nothing.
- `notification_item/1` shows the title, the body, the kind label as a `<.status_badge kind="neutral">`, and a relative time in a `<time datetime=...>`. Unread items have a dot and `data-unread`.

- [ ] **Step 1: Write the failing tests**

Mount `DashboardLive` as a member.

- `#notification-bell` shows no badge. After `notify` and `DeliverJob.run/1`, the badge shows `1` without a reload.
- Opening the panel lists the item. "Mark read" clears the badge.
- A forged `mark_read` event with another user's id leaves that row unread.
- With 120 unread rows the badge shows `99+`.
- The layout of a non-account page (`/users/settings`) has no bell.

- [ ] **Step 2: Run to verify they fail**

- [ ] **Step 3: Implement**

- [ ] **Step 4: Run to verify they pass, then render the bell**

Start the app and use the verify-goodbase skill's `scripts/ui` (or `agent-browser`) to screenshot the header with 0, 3 and 120 unread notifications, the open panel, and the light and dark themes at 1280px and 360px wide. Inspect each screenshot against DESIGN.md.

---

### Task 11: Inbox page

**Files:**
- Create: `apps/goodbase_web/lib/goodbase_web/live/notifications_live.ex`
- Modify: `apps/goodbase_web/lib/goodbase_web/router.ex` (`:account_scoped` session: `live "/notifications", NotificationsLive, :index` and `live "/notifications/:id/open", NotificationsLive, :open`)
- Modify: `apps/goodbase_web/lib/goodbase_web/components/layouts.ex` (a "Notifications" sidebar item with its unread count is optional; leave it out unless DESIGN.md's sidebar calls for one)
- Test: `apps/goodbase_web/test/goodbase_web/live/notifications_live_test.exs`

**Interfaces:**
- `:index` follows `GoodBaseWeb.Admin.DebugLogLive.Index` for LiveFilter. It offers two filters: `unread` (a select with "Unread", always on, and the operator `:equals`) and `kind` (a select over `Catalog.all()` labels, operator `:equals`). The URL is the state. It shows a stream of `notification_item/1`, "Mark all read", a "Load more" button that uses `after`, and an `<.empty_state>` ("No notifications yet." / "No unread notifications.").
- `handle_notification({:notification, id}, socket)` inserts the new item at the top when it matches the filters. `{:notifications_marked, _}` reloads the visible page.
- `:open` marks `:id` read and `push_navigate`s to its path. An id that is not the caller's, or has no path, goes to the inbox with no flash.

- [ ] **Step 1: Write the failing tests**

- It lists three notifications newest first, and the unread filter in the URL hides read ones.
- The kind filter narrows the list. A bogus `kind` param is ignored without a crash.
- "Load more" appends the next page.
- A new notification arrives live at the top.
- `/notifications/<own id>/open` marks it read and navigates to its path. `/notifications/<other user's id>/open` lands on the inbox and leaves that row unread.

- [ ] **Step 2: Run to verify they fail**

- [ ] **Step 3: Implement**

- [ ] **Step 4: Run to verify they pass, then render it**

Screenshot the inbox in its empty, mixed read/unread and filtered states, at 1280px and 360px.

---

### Task 12: Notification settings page

**Files:**
- Create: `apps/goodbase_web/lib/goodbase_web/live/notification_settings_live.ex`
- Modify: `apps/goodbase_web/lib/goodbase_web/router.ex` (`live "/settings/notifications", NotificationSettingsLive, :index` in `:account_scoped`)
- Modify: `apps/goodbase_web/lib/goodbase_web/components/layouts/dashboard.html.heex` (a "Notifications" item in the user menu, `id="dashboard-notification-settings-link"`, shown when `assigns[:current_account]`)
- Test: `apps/goodbase_web/test/goodbase_web/live/notification_settings_live_test.exs`

**Interfaces:**
- Open to every member with no permission. It reads and writes only the viewer's own preferences.
- One `<.panel>` per source (title = `Source.name()`). In each panel, one row per kind (`id="kind-<source>-<name>"`, with `:` replaced by `-`) holding:
  - the label and description
  - In-app: a `<.switch>` (On/Off)
  - Email: a `<.choice_group>` with "Immediately", "Digest" and "Off". Show the help text "Digest emails start in a later release." under the group until phase 2 ships, because a digest choice sends nothing yet.
  - a muted "Default" or "Custom" marker per channel, and a "Reset" `<.button variant="ghost">` when either channel has an override
- Each change calls `update_preferences/2` with a single entry and flashes "Saved." or the error. Changes to an email choice are debounced on the client (`phx-debounce="400"` on the group) so arrow-keying through the options saves only the last one (goodcases' requirement).
- A locked kind (`allowed: false`) shows its stored values with controls disabled, and `aria-describedby` points to the text "Your roles don't include this notification. An account admin can change that." When every kind is locked, an `<.notice>` reads "You don't receive any notifications in this account."
- It exports `permissions_changed(socket)` and reloads preferences, so locks follow role changes without a reload.
- Every row fits a 360px viewport without horizontal scrolling.

- [ ] **Step 1: Write the failing tests**

- A member sees every kind grouped under "Members" and "Fixture".
- Setting `fixture:ping` email to Off saves, the row shows "Custom", and `preferences/1` agrees.
- Reset restores "Default" on both channels.
- A plain Member sees `members:joined` and `fixture:restricted_ping` locked, with disabled controls and the explanation.
- Granting `members:invite` to their role while the page is open (through `Authorization.update_role/4`) unlocks `members:joined` without a reload.
- A forged `update` event for a locked kind still saves the override, because overrides of blocked kinds are allowed. A forged event with an unknown kind shows an error flash and does not crash.
- The user menu links to the page.

- [ ] **Step 2: Run to verify they fail**

- [ ] **Step 3: Implement**

- [ ] **Step 4: Run to verify they pass, then render it**

Screenshot the page with defaults, with an override, with locked kinds, with everything locked, and the saved flash, at 1280px and 360px in both themes. Record a short clip of arrow-keying through an email choice and check that it saves once.

---

### Task 13: API

**Files:**
- Create: `apps/goodbase_web/lib/goodbase_web/controllers/api/v1/notification_controller.ex`, `notification_kind_controller.ex`, `notification_preference_controller.ex`
- Create: `apps/goodbase_web/lib/goodbase_web/schemas/notification.ex`, `notification_list_response.ex`, `notification_read_request.ex`, `notification_read_response.ex`, `notification_kind_list_response.ex`, `notification_preferences_response.ex`, `notification_preferences_update_request.ex`, `validation_error_response.ex` (only if no 422 schema exists already; check `GoodBaseWeb.FallbackController` and `ChangesetJSON` first)
- Modify: `apps/goodbase_web/lib/goodbase_web/router.ex` (the upstream `/api/v1` scope)
- Test: `apps/goodbase_web/test/goodbase_web/controllers/api/v1/notification_*_test.exs`

**Interfaces** (each controller follows `MeController`: `use GoodBaseWeb.ApiAccess`, `access`, `operation`, and `action_fallback`):
- `GET /me/notifications` → `NotificationController.index`, `access scope: :read, permission: nil`. Query params `unread`, `kind`, `limit`, `after`. The response is `{data: [notification], next_after: id | null}`. Each notification is `{id, kind, kind_label, title, body, path, subject: {type, id} | null, actor_user_id, read_at, inserted_at}`, where `path` is the absolute URL from `links.url/1` or null. Errors: 422 for a malformed param or unknown kind, 404 for an `after` outside the inbox.
- `POST /me/notifications/read` → `NotificationController.read`, `scope: :write`. The body is `{ids: [...]}` or `{all: true}`; both, neither or a bad shape is 422. The response is `{data: {read_count}}`.
- `GET /notification-kinds` → `NotificationKindController.index`, `scope: :read`. The response is `{data: [{name, label, description, source, permission, defaults: {in_app, email}, allowed}]}`.
- `GET /me/notification-preferences` → `NotificationPreferenceController.show`, `scope: :read`. The response is `{data: [{kind, allowed, in_app: {delivery, source}, email: {delivery, source}}]}`.
- `PATCH /me/notification-preferences` → `NotificationPreferenceController.update`, `scope: :write`. The body is `{entries: [{kind, channel, delivery | null}]}`. The response is the same as GET. An invalid entry is 422 with `{errors: {entries: [{index, field, message}]}}`.

- [ ] **Step 1: Write the failing tests**

- For each operation, a happy path checked with `OpenApiSpex.TestAssertions.assert_schema/3`, using an `sk_` key with the right scope.
- A read-only key gets 403 on the two writes.
- An unknown kind is 422 on index and patch, with nothing applied for a partly bad patch.
- Another user's id as `after` is 404, and another user's id in `read` returns `read_count: 0`.
- `path` is absolute.

- [ ] **Step 2: Run to verify they fail**

- [ ] **Step 3: Implement**

- [ ] **Step 4: Run to verify they pass**

Run: `mix test apps/goodbase_web/test/goodbase_web/controllers/api`
Expected: PASS, including the existing spec-coverage tests.

---

### Task 14: CLI

**Files:**
- Modify: `clients/cli/src/commands/base.rs`
- Create: `clients/cli/help/notifications.txt`, `clients/cli/help/notification-kinds.txt`, `clients/cli/help/notification-preferences.txt`
- Modify: `clients/cli/src/format.rs` (views for the inbox and preferences tables)
- Modify: `clients/cli/openapi.json` (generated)
- Test: `clients/cli/tests/api.rs`

**Interfaces** (in the `Resource` and `op` style of `base.rs`):
- `notifications`: `list` (default, `GET /me/notifications`, `.query()`, a table view with the columns unread dot, kind, title and time) and `read` (`POST /me/notifications/read`, `.body()`, for example `--ids a,b` or `--all true`, following how the CLI maps flags to a body; read `request.rs` first).
- `notification-kinds`: `list` (`GET /notification-kinds`, a table with name, label, allowed and defaults).
- `notification-preferences`: `get` (default) and `set` (`PATCH`, `.body()`). The help gives an example that turns one kind's email off.

- [ ] **Step 1:** Run `just cli spec` with the app running, to refresh `openapi.json`. The test that compares the spec with the commands now fails.
- [ ] **Step 2:** Add the resources, help files and views. Add one `tests/api.rs` case per new operation in the style of the existing `me` test: the request line and body sent, and the table printed.
- [ ] **Step 3:** Run `just cli check`. Expected: PASS.

---

### Task 15: Docs and verification skill

**Files:**
- Modify: `app/README.md` (a new "Notifications" section after "Roles and permissions")
- Modify: `app/AGENTS.md` (a short "Notifications" section, in the style of "Account members and roles")
- Create: `.claude/skills/verify-goodbase/features/notifications.md`
- Modify: `.claude/skills/verify-goodbase/features/README.md` (list it)

The README section is a worked example. It shows a user app's `MyApp.Billing.Notifications` source with one kind gated by `billing:view`, a `render/2` that hides the path when the reader lost access, the config line, a `notify/4` call inside `permission_transaction/3` with a `dedupe_key`, and a test that calls `DeliverJob.run/1` and asserts the email. It also says that `config/runtime.exs` lists the upstream PgFlow jobs and a user app appends its own.

The `AGENTS.md` section states the rules a user app must follow:
- Declare kinds in a source listed under `config :goodbase, GoodBase.Notifications, sources: [...]`, never in an upstream app.
- Kinds are additive: never rename one.
- Call `notify/4` inside the transaction of the change it reports.
- Put no secrets in `params`.
- `render/2` must not raise and must re-check access.
- Security email stays out of notifications.

The feature file follows `account-roles.md`. Its sub-features are `bell-live`, `inbox-filters`, `mark-read`, `open-marks-read`, `settings-change`, `settings-locked`, `unsubscribe-get-safe`, `unsubscribe-post`, and `members-kinds` (invite and role change produce the expected notifications). Write each with its preconditions and `$S/ui` steps, and drive every step once against the running app before saving the file.

- [ ] **Step 1:** Write the three docs.
- [ ] **Step 2:** Drive the feature file end to end with the verify-goodbase skill, and fix the file or the code where they disagree.

---

### Task 16: Final gate

- [ ] Run `mix precommit` from `app/`. Expected: PASS, including `apps/goodbase_web/test/goodbase_web/design/`.
- [ ] Run `just cli check`. Expected: PASS.
- [ ] Run `mix ecto.rollback -n 2 && mix ecto.migrate` once more on the dev database.
- [ ] Re-read the Review Focus list and confirm that each pinned test exists and passes.
