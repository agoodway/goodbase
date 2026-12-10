# Support App Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Add `apps/goodbase_support`, an optional upstream umbrella app that provides a sticky LiveView chat widget for anonymous and signed-in users, customer ticket views in the dashboard, an `/admin/support` ticket and live-chat console for superadmins, and a pluggable bot responder with a built-in `Req`-based xAI Grok adapter.

**Architecture:** Build `apps/goodbase_support` on top of `:goodbase` and `:goodbase_web` with zero external dependencies and zero coupling to `:goodbase_analytics` or `:goodbase_routines`. Separate `support_sessions` (live chats) from `support_tickets` (linked via nullable `session_id`), keep `support_messages` and `support_ticket_entries` append-only with strict `:public` / `:internal` visibility separation, and drive real-time chat and streaming bot turns over `GoodBase.PubSub`. Extend `goodbase_web` with one generic `:root_body` layout hook (reusing the `:browser_router` list, `:browser_plugs`, and login telemetry event introduced by the GoodAnalytics integration).

**Tech Stack:** Elixir, Phoenix 1.8, Phoenix LiveView 1.2, Ecto, PostgreSQL, PgFlow, LiveFilter, Req, Solid (EmailTemplates), ExUnit, `Req.Test`.

**Spec:** `docs/superpowers/specs/2026-12-10-support-app-design.md`. Read it first.

**Related work:** GoodAnalytics integration (`T-8b402c64-cf43-4c27-9869-7e2478e9f3b3`) introduces three shared generic hooks in `goodbase_web`: keyword-list `:browser_router`, `:browser_plugs`, and the `[:goodbase_web, :user_auth, :logged_in]` telemetry event. Task 1 checks whether those are already on the branch before adding them alongside `:root_body`.

## Global Constraints

- All paths are under `app/` unless rooted at `docs/` or repo root. Run Mix commands from `app/`.
- `apps/goodbase` and `apps/goodbase_web` never reference any `GoodBase.Support*` module or `:goodbase_support` config. Every change in Task 1 is generic.
- `apps/goodbase_support` depends only on `{:goodbase, in_umbrella: true}` and `{:goodbase_web, in_umbrella: true}`. Add no new Hex or Git dependencies.
- `apps/goodbase_support` never depends on `:goodbase_analytics`, `:good_analytics`, or `:goodbase_routines`. GoodAnalytics enrichment uses `Code.ensure_loaded?(GoodAnalytics)` behind `GoodBase.Support.VisitorContext`.
- Plain Ecto migrations in `apps/goodbase_support/priv/repo/migrations`. No `ecto_evolver`.
- Keep moduledocs, `@doc`, and `@spec` on every public function (`doctor` and `dialyzer` run in `mix precommit`).
- Follow `DESIGN.md` and `app/AGENTS.md`: use `GoodBaseWeb.Components.*` (including `Conversation`, `Actions`, `Forms`, `Dialogs`, `Data`, `Status`, `Page`) and `LiveFilter`; no daisyUI classes, no hex/palette colors, sentence-case labels, visible focus, light/dark themes, 400px mobile width.
- Every email goes through `GoodBase.EmailTemplates` (Liquid files in `apps/goodbase_support/priv/email_templates/support/`).
- Every HTTP call in the Grok adapter uses `Req` with injectable `req_options` for `Req.Test`.
- Do not commit unless the user asks.
- Finish with `mix precommit` passing and visual verification via `verify-goodbase`.

## Review Focus

- **Internal note leakage:** `:internal` messages and `:internal` ticket entries must never appear in customer context queries, customer LiveView assigns/streams, customer PubSub topics (`"support:session:*"`, `"support:ticket:*"`), or customer emails. Pinned in Tasks 4, 7, and 8.
- **Human takeover race:** An admin replying or clicking "Take over" while a Grok task is streaming must prevent the bot from committing a `:bot` message afterwards. Pinned in Task 6.
- **Anonymous ticket email gate:** Creating a ticket anonymously (from the widget UI or via Grok's `create_support_ticket` tool) must fail/prompt when `visitor_email` is blank and succeed once email is captured. Pinned in Tasks 4, 6, and 7.
- **Anonymous-to-user merge on sign-in:** Logging in merges matching anonymous sessions and tickets onto `user.id` without breaking login if an error occurs. Pinned in Task 3.
- **Account permission boundaries:** `support:view` shows only the caller's own tickets in that account; `support:manage` shows all tickets for that account and never another account's; non-superadmins get 404 on `/admin/support/*`. Pinned in Tasks 4, 7, and 8.
- **Impersonation refusal:** `Scope.impersonating?/1` hides `WidgetLive` and rejects customer-side chat/ticket writes. Pinned in Tasks 4 and 7.
- **Abuse guardrails:** Per-IP rate limiting and `max_anonymous_bot_turns` bound anonymous chat and Grok API usage. Pinned in Tasks 3 and 6.
- **Clean removal:** Deleting `apps/goodbase_support` and its config lines leaves `goodbase` and `goodbase_web` compiling and passing tests. Checked in Task 9.

---

### Task 1: Generic `goodbase_web` extension hooks

**Files:**
- Modify: `apps/goodbase_web/lib/goodbase_web/browser_router.ex` (if not yet updated by GoodAnalytics)
- Create: `apps/goodbase_web/lib/goodbase_web/plugs/browser_plugs.ex` (if not yet added by GoodAnalytics)
- Modify: `apps/goodbase_web/lib/goodbase_web/user_auth.ex` (if login telemetry event not yet added)
- Modify: `apps/goodbase_web/lib/goodbase_web/components/layouts.ex`
- Modify: `apps/goodbase_web/lib/goodbase_web/components/layouts/root.html.heex`
- Modify: `config/config.exs`
- Test: `apps/goodbase_web/test/goodbase_web/user_browser_router_test.exs`
- Test: `apps/goodbase_web/test/goodbase_web/user_auth_test.exs`

**Interfaces:**
- Produces:
  - `config :goodbase_web, :browser_router` accepting either a module or a keyword list of `key: Module` (skipping `key: false`), dispatching to the first router whose `Phoenix.Router.route_info(router, conn.method, conn.path_info, conn.host) != :error`.
  - `config :goodbase_web, :browser_plugs, []` executed at the end of `:browser` (after `:fetch_current_scope_for_user`), stopping on `conn.halted`.
  - Telemetry event `[:goodbase_web, :user_auth, :logged_in]` emitted in `GoodBaseWeb.UserAuth.log_in_user/3` with measurements `%{}` and metadata `%{conn: conn, user: user}` (before `renew_session` clears session state, with `conn` carrying `req_cookies`).
  - `config :goodbase_web, :root_body, []` rendered via `GoodBaseWeb.Layouts.root_body/1` right before `</body>` in `root.html.heex`, passing `%{__changed__: nil, conn: @conn, current_scope: @current_scope, current_account: @current_account}` to each valid `{Module, :function}` entry without a wrapper element.

- [ ] **Step 1: Check existing hooks on the current branch**

Inspect `browser_router.ex`, `user_auth.ex`, and `layouts.ex` to see whether the GoodAnalytics prerequisite hooks (`routers/0`, `BrowserPlugs`, `[:goodbase_web, :user_auth, :logged_in]`) are already present. Skip re-implementing any that already exist; implement the missing ones plus `:root_body`.

- [ ] **Step 2: Write failing tests**

In `apps/goodbase_web/test/goodbase_web/user_browser_router_test.exs`:
- Test keyword-list `:browser_router` dispatching across two routers in order, skipping `key: false`, and returning 404 when none matches.
- Test `:browser_plugs` running in config order after `:fetch_current_scope_for_user`, skipping `key: false`, and halting early when a plug halts `conn`.
- Test `:root_body` rendering `{Module, :function}` components before `</body>` on both controller (`GET /`) and LiveView (`live/2`) pages, passing `conn`, `current_scope`, and `current_account`, and skipping `false` / unloaded / unexported entries.

In `apps/goodbase_web/test/goodbase_web/user_auth_test.exs`:
- Test `log_in_user/3` emits `[:goodbase_web, :user_auth, :logged_in]` with `%{conn: conn, user: user}`.

Run: `mix test apps/goodbase_web/test/goodbase_web/user_browser_router_test.exs apps/goodbase_web/test/goodbase_web/user_auth_test.exs` — Expected: FAIL.

- [ ] **Step 3: Implement the generic hooks**

- In `GoodBaseWeb.BrowserRouter`: add `routers/0` handling a module or keyword list (filtering out `false` and non-atoms), dispatch via `Enum.find(routers(), &(Phoenix.Router.route_info(&1, conn.method, conn.path_info, conn.host) != :error))`, and append `plug GoodBaseWeb.Plugs.BrowserPlugs` to `:browser` in `pipelines/0`.
- Add `GoodBaseWeb.Plugs.BrowserPlugs` implementing `Plug` (`init/1`, `call/2`) reading `Application.get_env(:goodbase_web, :browser_plugs, [])` at runtime, accepting `Module` or `{Module, opts}`.
- In `GoodBaseWeb.UserAuth.log_in_user/3`: emit `:telemetry.execute([:goodbase_web, :user_auth, :logged_in], %{}, %{conn: conn, user: user})` right after `Audit.log`.
- In `GoodBaseWeb.Layouts`: add `root_body/1` (sharing a generic `configured_components/1` helper with `top_bar_widgets/1` and `root_head/1` if present) and render `<.root_body conn={@conn} current_scope={assigns[:current_scope]} current_account={assigns[:current_account]} />` at the bottom of `root.html.heex` before `</body>`.
- Add `config :goodbase_web, :browser_plugs, []` and `config :goodbase_web, :root_body, []` in `config/config.exs`.

Run: `mix test apps/goodbase_web/test/goodbase_web/user_browser_router_test.exs apps/goodbase_web/test/goodbase_web/user_auth_test.exs` — Expected: PASS.

---

### Task 2: App scaffold, migrations, schemas, and permissions

**Files:**
- Create: `apps/goodbase_support/{mix.exs,.formatter.exs,README.md}`
- Create: `apps/goodbase_support/test/{test_helper.exs,support/data_case.ex,support/conn_case.ex,support/support_fixtures.ex}`
- Create: `apps/goodbase_support/priv/repo/migrations/20261210140000_create_support_tables.exs`
- Create: `apps/goodbase_support/lib/goodbase/support.ex`
- Create: `apps/goodbase_support/lib/goodbase/support/application.ex`
- Create: `apps/goodbase_support/lib/goodbase/support/permissions.ex`
- Create: `apps/goodbase_support/lib/goodbase/support/{session,message,ticket,ticket_entry,unanswered_reminder}.ex`
- Modify: `config/config.exs` (`config :goodbase_support, ecto_repos: [GoodBase.Repo]`)
- Test: `apps/goodbase_support/test/goodbase/support/schemas_test.exs`

**Interfaces:**
- Produces:
  - OTP app `:goodbase_support` starting `GoodBase.Support.Application` (`ResponderRegistry`, `ResponderTaskSupervisor`, telemetry/DebugLog registration, login handler attach).
  - Ecto schemas `Session`, `Message`, `Ticket`, `TicketEntry`, `UnansweredReminder` with `transition_changeset/2` using `optimistic_lock(:status_version)`.
  - `GoodBase.Support.Permissions` (`GoodBase.Authorization.Feature`, key `"support"`, permissions `support:view`, `support:create`, `support:manage`).
  - `Ticket.formatted_number/1` (`"SUP-#{ticket.number}"`).

- [ ] **Step 1: Scaffold `apps/goodbase_support`**

Create `apps/goodbase_support/mix.exs` modeled on `apps/goodbase_routines/mix.exs` with `app: :goodbase_support`, `compilers: [:phoenix_live_view] ++ Mix.compilers()`, `deps: [{:goodbase, in_umbrella: true}, {:goodbase_web, in_umbrella: true}]`, and the umbrella `ecto.migrate` / `setup` / `test` aliases. Create `.formatter.exs` with `import_deps: [:ecto, :phoenix]` and `plugins: [Phoenix.LiveView.HTMLFormatter]`. Add `config :goodbase_support, ecto_repos: [GoodBase.Repo]` in `config/config.exs`.

- [ ] **Step 2: Write the schema migration**

Create `apps/goodbase_support/priv/repo/migrations/20261210140000_create_support_tables.exs` defining Postgres `ENUM` types and all six tables from the spec (`support_sessions`, `support_messages`, `support_tickets`, `support_ticket_entries`, `support_rate_limits`, `support_unanswered_reminders`) with:
- Explicit `on_delete:` on every FK (`:delete_all` for child rows of a session/ticket, `:nilify_all` for `accounts`/`users`/`session_id` references).
- `CHECK` constraints for:
  - `support_sessions`: `user_id IS NOT NULL OR visitor_token_hash IS NOT NULL` and `(status = 'closed') = (closed_at IS NOT NULL)`.
  - `support_messages`: `sender_type NOT IN ('bot', 'system') OR sender_user_id IS NULL` and `sender_type <> 'customer' OR visibility = 'public'`.
  - `support_tickets`: `requester_user_id IS NOT NULL OR requester_email IS NOT NULL` and `(status = 'closed') = (closed_at IS NOT NULL)`.
  - `support_ticket_entries`: `kind <> 'comment' OR (body IS NOT NULL AND length(trim(body)) > 0)` and `author_type <> 'customer' OR visibility = 'public'`.
- Indexes: `support_sessions(short_code)` unique, `support_sessions(visitor_token_hash)`, `support_sessions(user_id, last_message_at)`, `support_sessions(status, responder_mode, last_message_at)`, `support_messages(session_id, inserted_at)`, partial unique `support_messages(session_id, external_id) WHERE external_id IS NOT NULL`, `support_tickets(number)` unique, `support_tickets(account_id, status)`, `support_tickets(requester_user_id)`, `support_tickets(session_id)`, `support_ticket_entries(ticket_id, inserted_at)`, unique `support_rate_limits(bucket, window_started_at)`, unique `support_unanswered_reminders(session_id, anchor_message_id)`.
- Reversible `down/0` dropping tables and enum types in reverse dependency order.

- [ ] **Step 3: Write failing tests for schemas, constraints, permissions, and migration discovery**

In `apps/goodbase_support/test/goodbase/support/schemas_test.exs`:
- Assert `GoodBase.Release.migration_paths(GoodBase.Repo)` includes `goodbase_support`'s migrations directory.
- Assert DB `CHECK` constraints reject: a session with neither `user_id` nor `visitor_token_hash`; a closed session without `closed_at`; a customer message with `visibility: :internal`; a bot message with `sender_user_id`; a ticket with neither `requester_user_id` nor `requester_email`; a `:comment` ticket entry with blank body.
- Assert `Session.transition_changeset/2` and `Ticket.transition_changeset/2` raise/return stale error on `status_version` mismatch.
- Assert `GoodBase.Support.Permissions` satisfies `GoodBase.Authorization.Feature` with exact permission names and default roles.

Run: `mix test apps/goodbase_support/test/goodbase/support/schemas_test.exs` — Expected: FAIL.

- [ ] **Step 4: Implement schemas, permissions, and `Application`**

Implement `Session`, `Message`, `Ticket`, `TicketEntry`, `UnansweredReminder`, `Permissions`, and `Application` (starting `{Registry, keys: :unique, name: GoodBase.Support.ResponderRegistry}` and `{Task.Supervisor, name: GoodBase.Support.ResponderTaskSupervisor}`). Keep `Message` and `TicketEntry` strictly append-only (`updated_at: false`, insert changesets only).

Run: `mix test apps/goodbase_support/test/goodbase/support/schemas_test.exs` — Expected: PASS.

---

### Task 3: Rate limiting, anonymous visitor cookie, sign-in merge, and GoodAnalytics context adapter

**Files:**
- Create: `apps/goodbase_support/lib/goodbase/support/rate_limit.ex`
- Create: `apps/goodbase_support/lib/goodbase/support/visitor_token.ex`
- Create: `apps/goodbase_support/lib/goodbase/support/identity.ex`
- Create: `apps/goodbase_support/lib/goodbase/support/visitor_context.ex`
- Create: `apps/goodbase_support/lib/goodbase/support/visitor_context/good_analytics.ex`
- Create: `apps/goodbase_support/lib/goodbase/support_web/visitor_cookie_plug.ex`
- Test: `apps/goodbase_support/test/goodbase/support/rate_limit_test.exs`
- Test: `apps/goodbase_support/test/goodbase/support/identity_test.exs`
- Test: `apps/goodbase_support/test/goodbase/support/visitor_context_test.exs`
- Test: `apps/goodbase_support/test/goodbase/support_web/visitor_cookie_plug_test.exs`

**Interfaces:**
- Produces:
  - `GoodBase.Support.RateLimit.check(kind :: :anonymous_session | :anonymous_message, ip :: String.t(), visitor_hash :: binary() | nil) :: :ok | {:error, :rate_limited}` and `prune/1`.
  - `GoodBase.Support.VisitorToken`: `generate/0`, `hash/1`, `sign/1`, `verify/1`, `display_label/1`.
  - `GoodBase.SupportWeb.VisitorCookiePlug`: Plug reading/issuing `_goodbase_support_visitor` (`HttpOnly`, `SameSite=Lax`, `Secure` when endpoint uses HTTPS, 180d) and putting verified token in Phoenix session under `"support_visitor_token"` for signed-out visitors.
  - `GoodBase.Support.Identity`: `attach/0`, `merge_visitor_into_user/2` (merges anonymous sessions + tickets by `visitor_token_hash`, plus confirmed-email tickets where `requester_user_id IS NULL`).
  - `GoodBase.Support.VisitorContext` behaviour (`fetch/1`, `track/3`) and `GoodBase.Support.VisitorContext.GoodAnalytics` adapter.

- [ ] **Step 1: Write failing tests**

- `rate_limit_test.exs`: enforces configurable per-IP and per-visitor window limits on `support_rate_limits`, prunes expired windows, and emits `[:goodbase_support, :rate_limit, :rejected]` on rejection.
- `visitor_cookie_plug_test.exs`: signed-out request gets a signed `_goodbase_support_visitor` cookie and `"support_visitor_token"` in session; subsequent request reuses the same token; tampered cookie is replaced cleanly; signed-in request does not mint a new cookie and clears a leftover visitor cookie.
- `identity_test.exs`: emitting `[:goodbase_web, :user_auth, :logged_in]` with a `conn` carrying `_goodbase_support_visitor` merges the visitor's open/closed sessions (`user_id` set) and tickets (`requester_user_id` set), also merges an anonymous ticket matching a confirmed user's email (case-insensitive), does NOT merge unconfirmed-email tickets by email alone, and rescues unexpected errors without crashing login.
- `visitor_context_test.exs`: `GoodBase.Support.VisitorContext.GoodAnalytics.fetch/1` returns `:skip` when GoodAnalytics is not loaded or raises, and extracts landing page/referrer/UTM/device fields when given a mocked/available visitor result.

Run: `mix test apps/goodbase_support/test/goodbase/support/{rate_limit,identity,visitor_context}_test.exs apps/goodbase_support/test/goodbase/support_web/visitor_cookie_plug_test.exs` — Expected: FAIL.

- [ ] **Step 2: Implement modules and wire `Identity.attach/0` in `Application.start/2`**

- `RateLimit`: follow `GoodBase.Oauth.RateLimit`'s `ON CONFLICT DO UPDATE` pattern on `support_rate_limits`, deriving HMAC key from `GoodBaseWeb.Endpoint.config(:secret_key_base)` (or optional `:rate_limit_pepper` config). Defaults: 10 new sessions/IP/hour, 60 messages/IP/10min, 20 messages/visitor/5min (all configurable under `config :goodbase_support, :rate_limits`).
- `VisitorToken`: 32 random bytes base64url-encoded; `sign/1` and `verify/1` via `Plug.Crypto` using `Endpoint.config(:secret_key_base)` and salt `"goodbase_support_visitor"` (`max_age: 180 * 86_400`); `hash/1` via `:crypto.hash(:sha256, token)`; `display_label/1` deterministic `"Visitor #XXXX"` from the hash.
- `VisitorContext.GoodAnalytics`: check `Code.ensure_loaded?(GoodAnalytics)`, call `GoodAnalytics.resolve_visitor/2` in read-only mode (no `identify` or merge calls), wrap in `try/rescue` + `Logger.warning`.

Run: `mix test apps/goodbase_support/test/goodbase/support/{rate_limit,identity,visitor_context}_test.exs apps/goodbase_support/test/goodbase/support_web/visitor_cookie_plug_test.exs` — Expected: PASS.

---

### Task 4: Core `GoodBase.Support` context (sessions, messages, tickets, authz, audit)

**Files:**
- Create: `apps/goodbase_support/lib/goodbase/support/sessions.ex`
- Create: `apps/goodbase_support/lib/goodbase/support/tickets.ex`
- Create: `apps/goodbase_support/lib/goodbase/support/pubsub.ex`
- Modify: `apps/goodbase_support/lib/goodbase/support.ex` (public facade delegating to `Sessions` and `Tickets`)
- Modify: `apps/goodbase_support/lib/goodbase/support/application.ex` (register `GoodBase.DebugLog` telemetry capture + redaction keys)
- Test: `apps/goodbase_support/test/goodbase/support/sessions_test.exs`
- Test: `apps/goodbase_support/test/goodbase/support/tickets_test.exs`

**Interfaces:**
- Produces:
  - `GoodBase.Support.PubSub`: topic builders (`session_topic/1`, `admin_session_topic/1`, `admin_sessions_topic/0`, `ticket_topic/1`, `admin_tickets_topic/0`) and typed broadcast helpers ensuring `:internal` records broadcast only to admin topics.
  - Customer session functions (accepting `caller :: Scope.t() | %{visitor_token: String.t(), ip: String.t()}`):
    - `get_or_create_session/2`, `get_customer_session/2`, `list_customer_sessions/2`, `list_public_messages/1`, `send_customer_message/3`, `capture_visitor_email/3`.
  - Admin session functions (requiring superadmin `Scope.t()`):
    - `list_admin_sessions/2`, `get_admin_session/2`, `list_admin_messages/1`, `send_admin_message/4` (`visibility: :public | :internal`), `take_over_session/2`, `hand_back_to_bot/2`, `close_session/2`, `reopen_session/2`.
  - Ticket functions:
    - `create_ticket_from_admin/2`, `create_ticket_from_chat/3` (for customer, admin, or bot), `list_customer_tickets/2`, `get_customer_ticket/2`, `list_public_ticket_entries/1`, `reply_to_ticket_as_customer/3`, `list_admin_tickets/2`, `get_admin_ticket/2`, `list_admin_ticket_entries/1`, `reply_to_ticket_as_admin/4`, `update_ticket/3`, `admin_stats/1`.

- [ ] **Step 1: Write failing tests for sessions and tickets**

In `sessions_test.exs`:
- Anonymous visitor creates session, sends message, idempotently deduplicates matching `external_id`, captures email, and cannot read another visitor's session.
- Signed-in member creates account-scoped session, enforces `support:create` via `Authorization.permission_transaction/3`, and refuses when `Scope.impersonating?(scope)`.
- Admin public reply automatically flips `responder_mode` from `:bot` to `:human`, sets `status: :waiting_on_customer`, updates `last_support_message_at`, and broadcasts to both public and admin topics.
- Admin `:internal` message does NOT flip `status` to `:waiting_on_customer`, does NOT appear in `list_public_messages/1`, and does NOT broadcast on `session_topic(id)`.
- Closing and reopening a session updates `closed_at` atomically and respects `optimistic_lock(:status_version)`.
- Non-superadmin calling any admin function returns `{:error, :unauthorized}`.

In `tickets_test.exs`:
- Superadmin creates standalone ticket (`source: :admin`, `session_id: nil`) for either an existing user/account or an external `requester_email`; `GoodBase.Audit` enqueues `support_ticket.created`.
- Customer creates ticket from chat (`source: :chat_customer`, `session_id: session.id`): fails with `{:error, :email_required}` for anonymous visitor without email; succeeds once `visitor_email` is set; inserts `:system` card message into `support_messages` with `metadata: %{"event" => "ticket_created", ...}`.
- Admin creates ticket from chat (`source: :chat_admin`) and multiple tickets can link to the same `session_id`.
- Permission boundaries: member with `support:view` sees only their own tickets in `list_customer_tickets/2` and gets `{:error, :not_found}` on another member's ticket; member with `support:manage` sees all tickets for that account and never another account's.
- Admin `:internal` ticket note never appears in `list_public_ticket_entries/1` or broadcasts on `ticket_topic(id)`.
- `update_ticket/3` records `:status_change`, `:priority_change`, and `:assignment_change` entries in `support_ticket_entries`, updates `resolved_at`/`closed_at`, and audits each change.
- `list_admin_tickets/2` supports filtering by `status`, `priority`, `source`, `assigned_admin_id`, `account_id`, and `subject` substring.

Run: `mix test apps/goodbase_support/test/goodbase/support/{sessions,tickets}_test.exs` — Expected: FAIL.

- [ ] **Step 2: Implement `PubSub`, `Sessions`, `Tickets`, and `Support` facade**

- Guard every account-scoped customer write with `GoodBase.Authorization.permission_transaction/3` (checking `Scope.impersonating?/1` first).
- Guard every admin function with `Scope.superadmin?/1`.
- Wrap multi-step writes (message + session timestamp update, ticket + system chat card + audit log, ticket update + timeline entry + audit log) in `Repo.transaction/1`.
- Register `GoodBase.DebugLog.register(capture: [...], redact_keys: ["api_key", "visitor_token", "authorization"])` in `Application.start/2`.

Run: `mix test apps/goodbase_support/test/goodbase/support/{sessions,tickets}_test.exs` — Expected: PASS.

---

### Task 5: Notifications, email templates, and unanswered-chat reminders

**Files:**
- Create: `apps/goodbase_support/lib/goodbase/support/notifications.ex`
- Create: `apps/goodbase_support/lib/goodbase/support/email_templates.ex`
- Create: `apps/goodbase_support/priv/email_templates/support/{ticket_created,ticket_reply,ticket_resolved,admin_alert}.{subject,text,html}.liquid`
- Create: `apps/goodbase_support/lib/goodbase/support/emails.ex`
- Create: `apps/goodbase_support/lib/goodbase/support/reminders/{pending,sweep,deliver,sweep_job,deliver_job}.ex`
- Create: `apps/goodbase_support/priv/repo/migrations/20261210140100_compile_support_reminder_jobs.exs`
- Modify: `apps/goodbase_support/lib/goodbase/support/{tickets,sessions,application}.ex`
- Test: `apps/goodbase_support/test/goodbase/support/notifications_and_emails_test.exs`
- Test: `apps/goodbase_support/test/goodbase/support/reminders_test.exs`

**Interfaces:**
- Produces:
  - `GoodBase.Support.Notifications` (`GoodBase.Notifications.Source`, key `"support"`): `support:ticket_replied` and `support:ticket_status_changed`.
  - `GoodBase.Support.EmailTemplates` (`GoodBase.EmailTemplates.Source`, key `"support"`): `support:ticket_created`, `support:ticket_reply`, `support:ticket_resolved`, `support:admin_alert`.
  - `GoodBase.Support.Reminders.Sweep.run/0` and `Deliver.run/1`, wrapped in `PgFlow.Job` modules (`SweepJob` cron `"* * * * *"`, `DeliverJob` max_attempts 5) started by `GoodBase.Support.Application` when `config :goodbase, PgFlow` is present.

- [ ] **Step 1: Write failing tests**

In `notifications_and_emails_test.exs`:
- All four `GoodBase.Support.EmailTemplates` templates render strictly against their `sample` maps without errors (validating Liquid syntax and variables).
- `GoodBase.Support.Notifications.render/2` renders `support:ticket_replied` and `support:ticket_status_changed` with valid dashboard paths when the reader has `support:view` and returns `path: nil` when permission is missing or ticket was deleted.
- Admin public reply on an **account-scoped** ticket calls `GoodBase.Notifications.notify/4` and does NOT also send `support:ticket_reply` directly (no duplicate email).
- Admin public reply or resolution on an **anonymous / no-account** ticket sends `support:ticket_reply` / `support:ticket_resolved` via `GoodBase.EmailTemplates.deliver/3` to `requester_email`.
- Internal notes send zero customer notifications and zero customer emails.
- When `admin_alert_email` is set, creating a ticket or handing off from bot sends `support:admin_alert`.

In `reminders_test.exs`:
- `Reminders.Pending.due_sessions/2` uses a `JOIN LATERAL` query to find open `:human` sessions whose earliest unanswered customer message is older than `unanswered_reminder_minutes` and skips `:bot` sessions, `:closed` sessions, and sessions already answered.
- `Reminders.Sweep.run/0` inserts a `:queued` `support_unanswered_reminders` row idempotently per `(session_id, anchor_message_id)`.
- `Reminders.Deliver.run/1` claims with a `claim_token`, re-checks eligibility right before sending, delivers `support:admin_alert`, and marks `:sent`; if an admin replied in the meantime, marks `:cancelled` and sends nothing; stuck `:sending` rows older than 10 minutes transition to `:uncertain` and never auto-resend.

Run: `mix test apps/goodbase_support/test/goodbase/support/{notifications_and_emails,reminders}_test.exs` — Expected: FAIL.

- [ ] **Step 2: Implement notifications, Liquid templates, email delivery, and fenced reminders**

- Author clean, concise `.subject.liquid`, `.text.liquid`, and `.html.liquid` fragments (no `<html>`/`<body>` tags; `GoodBase.EmailTemplates.Layout` wraps HTML fragments).
- Follow `GoodBase.EmailTemplates.Sources.Accounts` for `@external_resource` and `Template.read_defaults/2`.
- Add `20261210140100_compile_support_reminder_jobs.exs` matching `20261209102147_compile_audit_jobs.exs` (`support_reminder_sweep` and `support_reminder_deliver`), and start their workers in `Application.start/2` inside a one-off `Task` when `is_list(Application.get_env(:goodbase, PgFlow))`.

Run: `mix test apps/goodbase_support/test/goodbase/support/{notifications_and_emails,reminders}_test.exs` — Expected: PASS.

---

### Task 6: Pluggable `Responder` behaviour, `ResponderRunner`, and built-in Grok adapter

**Files:**
- Create: `apps/goodbase_support/lib/goodbase/support/responder.ex`
- Create: `apps/goodbase_support/lib/goodbase/support/responder_context.ex`
- Create: `apps/goodbase_support/lib/goodbase/support/responder_runner.ex`
- Create: `apps/goodbase_support/lib/goodbase/support/responders/grok.ex`
- Modify: `apps/goodbase_support/lib/goodbase/support/sessions.ex` (trigger `ResponderRunner.maybe_respond/2` after customer message commits)
- Test: `apps/goodbase_support/test/goodbase/support/responder_runner_test.exs`
- Test: `apps/goodbase_support/test/goodbase/support/responders/grok_test.exs`

**Interfaces:**
- Produces:
  - `GoodBase.Support.Responder` behaviour (`respond(Message.t(), context()) :: {:ok, action()} | {:error, term()}`).
  - `GoodBase.Support.ResponderContext` behaviour (`system_prompt_addendum/3`, `extra_tools/3`, both optional).
  - `GoodBase.Support.ResponderRunner`: `maybe_respond/2` (returns `:ok` immediately after spawning under `ResponderTaskSupervisor` when eligible), `run_sync/2` (used by the task and deterministic tests).
  - `GoodBase.Support.Responders.Grok`: `Req`-based xAI OpenAI-compatible chat-completions + SSE streaming + tool-calling responder (`create_support_ticket`, `capture_visitor_email`, `escalate_to_human`, plus any `ResponderContext.extra_tools/3`).

- [ ] **Step 1: Write failing tests for `ResponderRunner` and `Responders.Grok`**

In `responder_runner_test.exs`:
- Does nothing when `bot_enabled: false`, when `session.responder_mode == :human`, when a configured feature flag is off for the account, or when `allow_anonymous_bot: false` on an anonymous session.
- Broadcasts `{:bot_stream_start, id}`, `{:bot_stream_chunk, id, delta}`, `{:bot_stream_end, id}` and persists one `:bot` message incrementing `bot_turn_count`.
- **Human takeover race**: a test responder pauses (via `send`/`receive` barrier), test executes `Support.take_over_session/2` (or `send_admin_message/4`) mid-flight, releases the responder, and asserts the bot output is discarded and zero `:bot` messages are inserted after takeover.
- Reaching `max_anonymous_bot_turns` automatically flips `responder_mode` to `:human`, posts a handoff message, and alerts admin without invoking the responder.
- Responder error/timeout emits `[:goodbase_support, :responder, :exception]`, broadcasts `{:bot_stream_end, id}`, and hands off to `:human` when `on_responder_error: :handoff`.

In `responders/grok_test.exs` (using `Req.Test`):
- Parses streamed SSE `data: {...}` deltas, invokes `on_chunk`, and returns `{:ok, {:reply, full_text, usage_meta}}`.
- Handles multi-round tool calls:
  - `create_support_ticket` on an anonymous session with no email returns `%{ok: false, reason: "email_required"}` to the next round so Grok asks for email.
  - `capture_visitor_email` updates `session.visitor_email`, followed by `create_support_ticket` returning `{:ok, {:create_ticket, attrs, reply_body, meta}}`.
  - `escalate_to_human` returns `{:ok, {:handoff, reason, reply_body, meta}}`.
- Appends `ResponderContext.system_prompt_addendum/3` and executes `ResponderContext.extra_tools/3` when configured.
- Respects `max_tool_rounds` and `timeout_ms` without looping forever.

Run: `mix test apps/goodbase_support/test/goodbase/support/responder_runner_test.exs apps/goodbase_support/test/goodbase/support/responders/grok_test.exs` — Expected: FAIL.

- [ ] **Step 2: Implement `Responder`, `ResponderContext`, `ResponderRunner`, and `Responders.Grok`**

- In `ResponderRunner`: serialize per `session.id` through `ResponderRegistry`; lock `support_sessions` row `FOR UPDATE` before committing bot reply/ticket/handoff to verify `responder_mode == :bot` and no newer admin message arrived.
- In `Responders.Grok`: parse SSE line-by-line cleanly across arbitrary TCP chunk boundaries in `Req`'s `into:` collector (buffer incomplete lines between chunks, accumulate tool-call argument fragments by tool index, ignore `[DONE]` and keep-alive comments). Keep secrets out of telemetry and logs.
- Wire `ResponderRunner.maybe_respond(session, message)` after commit in `Sessions.send_customer_message/3`.

Run: `mix test apps/goodbase_support/test/goodbase/support/responder_runner_test.exs apps/goodbase_support/test/goodbase/support/responders/grok_test.exs` — Expected: PASS.

---

### Task 7: Sticky floating chat widget (`WidgetLive`) and customer dashboard pages

**Files:**
- Create: `apps/goodbase_support/lib/goodbase/support_web.ex`
- Create: `apps/goodbase_support/lib/goodbase/support_web/router.ex`
- Create: `apps/goodbase_support/lib/goodbase/support_web/widget.ex`
- Create: `apps/goodbase_support/lib/goodbase/support_web/live/widget_live.ex`
- Create: `apps/goodbase_support/lib/goodbase/support_web/live/dashboard_support_live/index.ex`
- Create: `apps/goodbase_support/lib/goodbase/support_web/live/dashboard_support_live/ticket_show.ex`
- Test: `apps/goodbase_support/test/goodbase/support_web/live/widget_live_test.exs`
- Test: `apps/goodbase_support/test/goodbase/support_web/live/dashboard_support_live_test.exs`

**Interfaces:**
- Produces:
  - `GoodBase.SupportWeb`: web macros (`:live_view`, `:html`) importing `GoodBaseWeb.CoreComponents` and `GoodBaseWeb.Components.*`, aliasing `GoodBaseWeb.Layouts`, attaching `GoodBaseWeb.CorrelationHook` and `GoodBaseWeb.AuditRequestInfo`.
  - `GoodBase.SupportWeb.Widget.launcher/1`: `:root_body` component calling `Phoenix.LiveView.Controller.live_render(@conn, GoodBase.SupportWeb.WidgetLive, id: "support-widget", sticky: true, session: %{"current_account_id" => ..., "start_path" => ...})`, returning empty markup on `/admin/*` or when `Scope.impersonating?(current_scope)`.
  - `GoodBase.SupportWeb.Router` (`use GoodBaseWeb.BrowserRouter`):
    - `account_scope GoodBase.SupportWeb`: `/support`, `/support/tickets/new`, `/support/tickets/:id` (gated by `{GoodBaseWeb.UserAuth, {:require_permission, "support:view"}}`).
    - `admin_scope GoodBase.SupportWeb.Admin` (wired in Task 8).

- [ ] **Step 1: Write failing LiveView tests**

In `widget_live_test.exs`:
- Anonymous visitor on `/` sees the closed launcher (`#support-widget-launcher`), opens the panel (`#support-widget-panel`), sends a message, sees it rendered in `#support-widget-messages` via `Conversation` markup, reloads, and sees the persisted transcript.
- Clicking "Create ticket" as an anonymous visitor without email prompts inline for email; submitting email + subject + description creates a linked ticket and displays the ticket pill (`SUP-...`) and system card.
- Live PubSub events (`{:bot_stream_chunk, ...}`, `{:message_created, ...}`) update the widget live; `:internal` admin notes never render; arriving public messages while minimized show the unread dot (`#support-widget-unread`).
- Widget does not render on `/admin/*` and does not render while impersonating.

In `dashboard_support_live_test.exs`:
- Member with `support:view` and `support:create` opens `/dashboard/accounts/:slug/support`, filters tickets with `LiveFilter`, opens "New ticket" `<.editor_dialog>`, creates a ticket, navigates to `/support/tickets/:id`, posts a reply, and sees status events in `<.timeline>`.
- Member without `support:manage` cannot see or open another member's ticket; member with `support:manage` sees all tickets for the account.
- Internal admin notes on the ticket do not appear in the rendered HTML.
- Member without `support:create` sees read-only views with creation/reply controls hidden and forged events refused.

Run: `mix test apps/goodbase_support/test/goodbase/support_web/live/{widget_live,dashboard_support_live}_test.exs` — Expected: FAIL.

- [ ] **Step 2: Implement `SupportWeb`, `Router`, `WidgetLive`, and `DashboardSupportLive`**

- Follow `DESIGN.md` and `app/AGENTS.md`:
  - Use `phx-update="stream"` for messages and ticket entries, `to_form/2` for all forms, unique DOM IDs on interactive elements, and a small colocated `.ScrollToBottom` hook (prefixed with `.`) to auto-scroll the chat transcript on new messages without raw `<script>` tags.
  - Use `LiveFilter` with `offered_filters/1` (matching `GoodBaseWeb.Admin.DebugLogLive.Index`) on `DashboardSupportLive.Index`.
  - Use semantic theme tokens only (`bg-base-100`, `bg-base-200`, `border-base-300`, `text-primary`, `text-muted`). Check mobile layout at 400px (full-width docked panel for `WidgetLive`).

Run: `mix test apps/goodbase_support/test/goodbase/support_web/live/{widget_live,dashboard_support_live}_test.exs` — Expected: PASS.

---

### Task 8: Admin support console (`/admin/support` tickets and live chats)

**Files:**
- Create: `apps/goodbase_support/lib/goodbase/support_web/live/admin/sub_nav.ex`
- Create: `apps/goodbase_support/lib/goodbase/support_web/live/admin/tickets_live/index.ex`
- Create: `apps/goodbase_support/lib/goodbase/support_web/live/admin/tickets_live/show.ex`
- Create: `apps/goodbase_support/lib/goodbase/support_web/live/admin/chats_live/index.ex`
- Create: `apps/goodbase_support/lib/goodbase/support_web/live/admin/chats_live/show.ex`
- Modify: `apps/goodbase_support/lib/goodbase/support_web/router.ex` (add `admin_scope` routes)
- Test: `apps/goodbase_support/test/goodbase/support_web/live/admin/tickets_live_test.exs`
- Test: `apps/goodbase_support/test/goodbase/support_web/live/admin/chats_live_test.exs`

**Interfaces:**
- Produces:
  - `/admin/support` & `/admin/support/tickets/new` (`Admin.TicketsLive.Index`)
  - `/admin/support/tickets/:id` (`Admin.TicketsLive.Show`)
  - `/admin/support/chats` (`Admin.ChatsLive.Index`)
  - `/admin/support/chats/:id` (`Admin.ChatsLive.Show`)
  - All rendered inside `<Layouts.admin flash={@flash} current_scope={@current_scope} title="..." active={:support}>`.

- [ ] **Step 1: Write failing LiveView tests**

In `admin/tickets_live_test.exs`:
- Non-superadmin receives 404 on `/admin/support` and `/admin/support/tickets/:id`.
- Superadmin sees `<.stats>` counts, filters tickets with `<LiveFilter.bar>` (including ignoring unoffered operators in URL params), and creates a standalone ticket via `#admin-new-ticket-dialog` for both an existing user/account and a raw `requester_email`.
- On `TicketsLive.Show`, superadmin posts a public reply (broadcasts to customer) and an internal note (visible in admin with `Internal` tag, hidden from customer), changes status/priority/assignee (updating `<.timeline>`), and sees the linked chat transcript and optional GoodAnalytics visitor context card when present.

In `admin/chats_live_test.exs`:
- Non-superadmin receives 404 on `/admin/support/chats` and `/admin/support/chats/:id`.
- Superadmin sees live session updates when a customer sends a message, filters by `status` and `responder_mode`, clicks "Take over from bot" (switching mode to `:human`), sends both a public reply (arriving live in `WidgetLive`) and an internal note, clicks "Create ticket from chat" (`#admin-chat-create-ticket-dialog`) creating a linked `source: :chat_admin` ticket and posting a `:system` card in the chat, and closes/reopens the chat.

Run: `mix test apps/goodbase_support/test/goodbase/support_web/live/admin/{tickets_live,chats_live}_test.exs` — Expected: FAIL.

- [ ] **Step 2: Implement admin LiveViews and routes**

- Wire `admin_scope GoodBase.SupportWeb.Admin` in `GoodBase.SupportWeb.Router`.
- Build `TicketsLive.{Index,Show}` and `ChatsLive.{Index,Show}` strictly from `GoodBaseWeb.Components.*`, `LiveFilter`, and `Layouts.admin` with `phx-update="stream"` and `offered_filters/1`.
- Ensure the admin chat view renders visitor identity, account link, starting page URL, linked tickets list, and GoodAnalytics context snapshot (when `visitor_context` contains attribution keys).

Run: `mix test apps/goodbase_support/test/goodbase/support_web/live/admin/{tickets_live,chats_live}_test.exs` — Expected: PASS.

---

### Task 9: Config, docs, removability proof, `mix precommit`, and live verification

**Files:**
- Modify: `config/config.exs` (commented opt-in config block matching spec)
- Modify: `config/test.exs` (disable support web hooks by default so other apps' tests run isolated; `apps/goodbase_support/test/test_helper.exs` enables them)
- Modify: `config/runtime.exs` (`XAI_API_KEY`, `SUPPORT_BOT_ENABLED`, `SUPPORT_ADMIN_ALERT_EMAIL`)
- Modify: `apps/goodbase_web/test/goodbase_web/runtime_config_test.exs` (cover support runtime env vars)
- Modify: `README.md` (in `app/`), `AGENTS.md` (in `app/`), `../AGENTS.md` (repo root), `apps/goodbase_support/README.md`

- [ ] **Step 1: Add opt-in config and runtime env wiring**

- Add the commented opt-in config block in `app/config/config.exs` (keeping a fresh clone untouched until enabled, while `config :goodbase_support, ecto_repos: [GoodBase.Repo]` remains active for umbrella migrations).
- Wire `XAI_API_KEY`, `SUPPORT_BOT_ENABLED`, and `SUPPORT_ADMIN_ALERT_EMAIL` in `app/config/runtime.exs`; raise at prod boot only when `SUPPORT_BOT_ENABLED=true`, the responder is `GoodBase.Support.Responders.Grok`, and `XAI_API_KEY` is missing.
- Ensure `apps/goodbase_support/test/test_helper.exs` installs the support hooks, permission feature, notification source, and email template source cleanly for its own test suite without breaking `goodbase` or `goodbase_web` test suites.

- [ ] **Step 2: Update documentation**

- `app/README.md`: add a "Support" section covering turning it on, anonymous + signed-in chat, managing tickets in `/admin/support`, configuring the Grok bot (and implementing a custom `GoodBase.Support.Responder` or `ResponderContext`), optional GoodAnalytics enrichment, permissions, email templates, and removing the app.
- `app/AGENTS.md`: add a concise "Support" section documenting the extension points (`Responder`, `ResponderContext`, `VisitorContext`, permissions, and `root_body` hook).
- Root `AGENTS.md`: list `apps/goodbase_support` alongside `apps/goodbase_routines` as an optional upstream app.
- `apps/goodbase_support/README.md`: short pointer to the `app/README.md` section.

- [ ] **Step 3: Prove the app is cleanly removable**

Temporarily move `apps/goodbase_support` out of `app/apps/` (and comment `config :goodbase_support, ecto_repos:` in `config.exs`), run `mix compile --warnings-as-errors && mix test` from `app/` — Expected: PASS. Restore `apps/goodbase_support` and config.

- [ ] **Step 4: Run full quality gate**

Run from `app/`: `mix precommit` — Expected: PASS (`compile --warnings-as-errors`, `deps.unlock --unused`, `format --check-formatted`, `credo --strict`, `doctor`, `sobelow`, `dialyzer`, and full umbrella `test`, including the design-system contrast and visual guards).

- [ ] **Step 5: Verify visually and end-to-end in the running app**

Use the `verify-goodbase` skill on a disposable database with the opt-in support config enabled (and a local stub or `XAI_API_KEY` for Grok):
1. Visit `/` as an anonymous visitor, open the sticky chat widget, send a message, verify bot streaming/reply, trigger ticket creation (testing the email prompt), and capture screenshots in light and dark themes at desktop and 400px mobile widths.
2. Sign in as a seeded user, confirm the anonymous chat and ticket merged and appear at `/dashboard/accounts/:slug/support` and in the widget, and post a ticket reply.
3. Visit `/admin/support` and `/admin/support/chats` as a superadmin, create a standalone ticket, create a ticket from chat, take over a live chat from the bot, post both a public reply and an internal note, verify the internal note does not appear for the customer, and verify live reply delivery in the widget.
4. Save evidence under `.verify/goodbase/` and inspect every screenshot before reporting completion.
