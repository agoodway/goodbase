# Support app design

## Intent

GoodBase needs an optional customer support system with live chat, admin-managed support tickets, and optional AI bot handling (such as an xAI Grok bot). GoodSupport (`agoodway/goodsupport`, commit `8e010b2`) provides inspiration for database invariants, anonymous visitor continuity, email capture, and unanswered-chat reminders, but GoodSupport is a web-widget-to-Telegram bridge with no web agent inbox, no tickets, and no bot layer.

Add a new optional upstream umbrella app, `apps/goodbase_support`, following the opt-in pattern established by `apps/goodbase_routines` (`2026-12-09-routines-app-design.md`) and `apps/goodbase_analytics` (thread `T-8b402c64-cf43-4c27-9869-7e2478e9f3b3`). It delivers a sticky LiveView chat widget across public and dashboard pages, customer ticket and chat views inside the dashboard, an `/admin/support` ticket and live-chat console for superadmins, and a pluggable responder behaviour with a built-in `Req`-based xAI Grok adapter.

## Goals

- **Live chat for both anonymous and signed-in users**: A sticky floating LiveView widget (`sticky: true`) works across public pages and the authenticated dashboard over the existing `/live` socket, hidden on `/admin/*`.
- **Anonymous continuity and merge on sign-in**: Anonymous visitors get a signed `HttpOnly` cookie so their chat persists across reloads, can provide an email inline (required before creating a ticket), and automatically merge their sessions and tickets into their user account on sign-in.
- **Admin ticket and chat management**: Superadmins manage all tickets and live chats under `/admin/support`, create standalone tickets directly in `/admin`, create tickets linked to any chat session, post public replies or internal notes, assign tickets, and take over live chats from a bot.
- **Customer ticket visibility**: Signed-in account members view and reply to their tickets and past chats at `/dashboard/accounts/:account_slug/support` (gated by permissions). Anonymous visitors see linked ticket status pills inside the chat widget and receive email updates on replies and resolution.
- **Pluggable bot responder with built-in Grok adapter**: A `GoodBase.Support.Responder` behaviour defaults to off (human-only) and supports streaming replies, structured tool calls (`create_support_ticket`, `escalate_to_human`, `capture_visitor_email`), anonymous turn caps, and immediate human takeover. A built-in `GoodBase.Support.Responders.Grok` adapter calls xAI's API over `Req` with zero new Hex dependencies.
- **Optional GoodAnalytics enrichment**: When `apps/goodbase_analytics` is present, `goodbase_support` can optionally read visitor journey context (landing page, referrer, UTM source, recent pages) for the admin sidebar without depending on `:goodbase_analytics` or `:good_analytics`.
- **Clean opt-in and clean removal**: Nothing activates until configured, and deleting `apps/goodbase_support` plus its config lines leaves `goodbase`, `goodbase_web`, `goodbase_routines`, and `goodbase_analytics` compiling and passing tests unchanged.

## Non-goals

- A third-party `<script>` Shadow DOM widget and separate Phoenix Channel transport (GoodSupport's external embed model). The domain context stays transport-agnostic so an iframe embed or channel bridge can be added later without schema changes.
- Inbound email-to-ticket parsing (replying to notification emails to append ticket comments).
- File or image attachments in chat messages or ticket comments.
- External operator bridges (Telegram, Slack).
- JSON API (`/api/v1`) endpoints, Rust CLI commands, and MCP tools in v1.
- SLA timers, custom ticket fields, canned macros, or multi-department routing queues.

## Anti-goals

- `apps/goodbase` or `apps/goodbase_web` depending on `:goodbase_support` or referencing its modules.
- `apps/goodbase_support` depending on `:goodbase_analytics`, `:good_analytics`, or `:goodbase_routines`.
- A product having to edit `apps/goodbase_support` to customize bot prompts, plug in another LLM/Jido/webhook responder, or add product-specific bot tools.
- An anonymous visitor draining bot API spend without per-IP rate limits and per-session bot turn caps.
- A bot posting a reply into a session after a human admin has taken it over.
- Internal admin notes leaking to customers in LiveView assigns, PubSub payloads, or email notifications.
- An impersonating session (`Scope.impersonating?/1`) sending chat messages or creating tickets as the target user.

## Constraints

- **Upstream boundary**: `apps/goodbase` and `apps/goodbase_web` stay generic and extend through config, behaviours, and hooks (root `AGENTS.md`). `apps/goodbase_support` is an optional upstream app that depends on `{:goodbase, in_umbrella: true}` and `{:goodbase_web, in_umbrella: true}` and adds no external dependencies.
- **Shared hooks from the GoodAnalytics integration (`T-8b402c64-cf43-4c27-9869-7e2478e9f3b3`)**: This design builds on the generic `goodbase_web` hooks introduced there (`config :goodbase_web, :browser_router` accepting a keyword list of routers, `config :goodbase_web, :browser_plugs`, and the `[:goodbase_web, :user_auth, :logged_in]` telemetry event). If `goodbase_support` lands before that branch merges, those shared hooks land as a prerequisite commit in `goodbase_web`.
- **One new generic hook in `goodbase_web`**: Add `config :goodbase_web, :root_body, []` (keyword list of `key: {Module, :function}`), symmetric with `:root_head`, rendered right before `</body>` in `root.html.heex` with `conn`, `current_scope`, and `current_account`.
- **Migrations**: `config :goodbase_support, ecto_repos: [GoodBase.Repo]` keeps migrations in `apps/goodbase_support/priv/repo/migrations`, picked up automatically by umbrella `mix ecto.migrate` and `GoodBase.Release.migrate/0`.
- **UI and design system**: Follow `DESIGN.md` and `app/AGENTS.md`. Reuse `GoodBaseWeb.Components.Conversation` (`<.message>`, `<.bubble>`, `<.message_group>`), `LiveFilter`, `<.table>`, `<.stats>`, `<.timeline>`, `<.editor_dialog>`, `<.confirm_dialog>`, `<.sheet>`, and `<Layouts.admin>`. No daisyUI component classes, no hex or palette colors, and full light/dark and 400px mobile support.
- **HTTP client**: Use `:req` (`Req`) for the Grok adapter; never add `:httpoison`, `:tesla`, or `:httpc`.
- **Emails**: Every support email goes through `GoodBase.EmailTemplates` (Liquid templates under `apps/goodbase_support/priv/email_templates/`), never raw Elixir strings.
- **Module prefixes**: OTP app `:goodbase_support`, domain modules `GoodBase.Support.*`, web modules `GoodBase.SupportWeb.*`.

## Approaches

1. **Optional umbrella app (`apps/goodbase_support`) using a sticky LiveView widget + linked sessions and tickets (picked).** Reuses GoodBase's `/live` socket, theme tokens, `Conversation` components, `LiveFilter`, `Authorization`, `Notifications`, `EmailTemplates`, `Audit`, `DebugLog`, `PgFlow`, and `Req`. Adds zero external dependencies and stays cleanly deletable. Costs: one tiny `:root_body` hook in `goodbase_web` (plus the shared `browser_router` list and `browser_plugs` hooks from GoodAnalytics).
2. **Port GoodSupport's Shadow DOM TypeScript widget and Phoenix Channel.** Adds ~2,200 lines of TypeScript, a second esbuild profile, a new socket on `Endpoint`, per-origin CORS checks, and duplicated UI styling outside Tailwind/HEEx. Worth revisiting only if third-party cross-domain embedding without an iframe becomes a requirement. Rejected for v1.
3. **Collapse chat sessions and tickets into a single `tickets` table.** Forces every casual question or bot interaction to create a ticket row and prevents one chat session from spawning multiple distinct tickets (such as a billing issue and a bug report). Rejected in favor of separate `support_sessions` and `support_tickets` linked via nullable `support_tickets.session_id`.

## Design

### Upstream changes in `goodbase_web`

1. **Reuse from GoodAnalytics prerequisite**:
   - `config :goodbase_web, :browser_router` accepts a keyword list of `key: Module` routers dispatched in order via `Phoenix.Router.route_info/4`.
   - `config :goodbase_web, :browser_plugs` runs configured plugs at the end of `:browser`, after `:fetch_current_scope_for_user`.
   - `GoodBaseWeb.UserAuth.log_in_user/3` emits `[:goodbase_web, :user_auth, :logged_in]` with `%{conn: conn, user: user}`.
2. **New generic `root_body` hook**:
   - `config :goodbase_web, :root_body, []` in `app/config/config.exs`.
   - `GoodBaseWeb.Layouts.root_body/1` uses the same `configured_components/1` helper as `root_head/1` and `top_bar_widgets/1` (skipping `key: false`, unloaded modules, and missing functions).
   - `root.html.heex` renders `<.root_body conn={@conn} current_scope={assigns[:current_scope]} current_account={assigns[:current_account]} />` immediately before `</body>`.

Because `root.html.heex` renders only on full HTTP requests, `@conn` is always present, allowing a `root_body` component to call `Phoenix.LiveView.Controller.live_render(@conn, GoodBase.SupportWeb.WidgetLive, id: "support-widget", sticky: true)`.

### Data model

All tables live on `GoodBase.Repo` with `:binary_id` primary keys, Postgres `ENUM` types mapped via `Ecto.Enum`, explicit `on_delete` clauses, `optimistic_lock(:status_version)` on stateful transitions, and `CHECK` constraints enforcing invariants at the database level.

#### `support_sessions`

| Column | Type | Notes |
| --- | --- | --- |
| `id` | `binary_id` | PK |
| `short_code` | `string` | 6-char unambiguous alphanumeric, unique |
| `account_id` | `binary_id` | Nullable FK `accounts` (`on_delete: :nilify_all`) |
| `user_id` | `binary_id` | Nullable FK `users` (`on_delete: :nilify_all`) |
| `visitor_token_hash` | `binary` | Nullable SHA-256 of anonymous visitor cookie token, indexed |
| `visitor_name` | `string` | Nullable; deterministic pseudonym for anonymous visitors or provided name |
| `visitor_email` | `string` | Nullable; captured inline or during ticket creation |
| `ga_visitor_id` | `binary_id` | Nullable soft reference to GoodAnalytics visitor (no cross-schema FK) |
| `visitor_context` | `map` | Default `%{}`; starting URL, user-agent summary, optional GoodAnalytics snapshot |
| `status` | enum `support_session_status` | `:open \| :waiting_on_support \| :waiting_on_customer \| :closed`, default `:open` |
| `responder_mode` | enum `support_responder_mode` | `:human \| :bot`, default from config |
| `assigned_admin_id` | `binary_id` | Nullable FK `users` (`on_delete: :nilify_all`) |
| `bot_turn_count` | `integer` | Default `0`; caps anonymous bot spend |
| `status_version` | `integer` | Default `1`; optimistic lock |
| `last_message_at` | `utc_datetime_usec` | Indexed for inbox ordering |
| `last_customer_message_at` | `utc_datetime_usec` | Nullable; supports unanswered-chat detection |
| `last_support_message_at` | `utc_datetime_usec` | Nullable; supports unread and availability checks |
| `closed_at` | `utc_datetime_usec` | Nullable |
| `inserted_at`, `updated_at` | `utc_datetime_usec` | |

Database constraints:
- `CHECK (user_id IS NOT NULL OR visitor_token_hash IS NOT NULL)` (every session has an owner).
- `CHECK ((status = 'closed') = (closed_at IS NOT NULL))`.
- Unlike GoodSupport, a `:closed` session can reopen when a customer sends a follow-up or an admin reopens it; `transition_changeset/2` clears `closed_at` under `optimistic_lock(:status_version)`.

#### `support_messages` (append-only; no `updated_at`)

| Column | Type | Notes |
| --- | --- | --- |
| `id` | `binary_id` | PK |
| `session_id` | `binary_id` | Not null FK `support_sessions` (`on_delete: :delete_all`), indexed with `inserted_at` |
| `sender_type` | enum `support_message_sender_type` | `:customer \| :admin \| :bot \| :system` |
| `sender_user_id` | `binary_id` | Nullable FK `users` (`on_delete: :nilify_all`) |
| `sender_label` | `string` | Nullable display label (agent name/email, `"Grok"`, visitor label) |
| `visibility` | enum `support_message_visibility` | `:public \| :internal`, default `:public` |
| `body` | `text` | Not null |
| `metadata` | `map` | Default `%{}`; stores system event details (ticket card, handoff reason) and bot model/token usage |
| `external_id` | `string` | Nullable; unique partial index `(session_id, external_id) WHERE external_id IS NOT NULL` |
| `inserted_at` | `utc_datetime_usec` | |

Database constraints:
- `CHECK (sender_type NOT IN ('bot', 'system') OR sender_user_id IS NULL)`.
- `CHECK (sender_type <> 'customer' OR visibility = 'public')`.
- Customer queries and customer-facing PubSub topics filter strictly to `visibility == :public`.

#### `support_tickets`

| Column | Type | Notes |
| --- | --- | --- |
| `id` | `binary_id` | PK |
| `number` | `bigint` | `GENERATED BY DEFAULT AS IDENTITY`, unique (formatted as `SUP-1001`) |
| `subject` | `string` | Not null, max 200 chars |
| `description` | `text` | Not null |
| `status` | enum `support_ticket_status` | `:open \| :in_progress \| :waiting_on_customer \| :resolved \| :closed`, default `:open` |
| `priority` | enum `support_ticket_priority` | `:low \| :normal \| :high \| :urgent`, default `:normal` |
| `source` | enum `support_ticket_source` | `:admin \| :chat_customer \| :chat_admin \| :chat_bot` |
| `account_id` | `binary_id` | Nullable FK `accounts` (`on_delete: :nilify_all`) |
| `requester_user_id` | `binary_id` | Nullable FK `users` (`on_delete: :nilify_all`) |
| `requester_email` | `string` | Nullable |
| `requester_name` | `string` | Nullable |
| `assigned_admin_id` | `binary_id` | Nullable FK `users` (`on_delete: :nilify_all`) |
| `created_by_user_id` | `binary_id` | Nullable FK `users` (`on_delete: :nilify_all`) |
| `session_id` | `binary_id` | Nullable FK `support_sessions` (`on_delete: :nilify_all`), indexed |
| `status_version` | `integer` | Default `1`; optimistic lock |
| `resolved_at` | `utc_datetime_usec` | Nullable |
| `closed_at` | `utc_datetime_usec` | Nullable |
| `inserted_at`, `updated_at` | `utc_datetime_usec` | |

Database constraints:
- `CHECK (requester_user_id IS NOT NULL OR requester_email IS NOT NULL)` (every ticket has a reachable requester).
- `CHECK ((status = 'closed') = (closed_at IS NOT NULL))`.

#### `support_ticket_entries` (append-only; no `updated_at`)

| Column | Type | Notes |
| --- | --- | --- |
| `id` | `binary_id` | PK |
| `ticket_id` | `binary_id` | Not null FK `support_tickets` (`on_delete: :delete_all`), indexed with `inserted_at` |
| `kind` | enum `support_ticket_entry_kind` | `:comment \| :status_change \| :assignment_change \| :priority_change` |
| `visibility` | enum `support_message_visibility` | `:public \| :internal`, default `:public` |
| `author_type` | enum `support_message_sender_type` | `:customer \| :admin \| :bot \| :system` |
| `author_user_id` | `binary_id` | Nullable FK `users` (`on_delete: :nilify_all`) |
| `body` | `text` | Nullable (required when `kind == :comment`) |
| `metadata` | `map` | Default `%{}` (for example `%{"from" => "open", "to" => "resolved"}`) |
| `inserted_at` | `utc_datetime_usec` | |

Database constraints:
- `CHECK (kind <> 'comment' OR (body IS NOT NULL AND length(trim(body)) > 0))`.
- `CHECK (author_type <> 'customer' OR visibility = 'public')`.

#### `support_rate_limits`

Fixed-window Postgres counter table (`id`, `bucket`, `window_started_at`, `count`, timestamps) using the same `ON CONFLICT DO UPDATE` pattern as `GoodBase.Oauth.RateLimit`, keyed by HMAC-SHA256 of `GoodBaseWeb.ClientIP` (for anonymous session creation and messages) and `visitor_token_hash` (for per-visitor bursts).

#### `support_unanswered_reminders` (PgFlow escalation ledger)

Optional reminder ledger modeled on GoodSupport's fenced delivery table (`id`, `session_id`, `anchor_message_id` unique per session, `state` in `:queued | :sending | :sent | :cancelled | :failed | :uncertain`, `claim_token`, `claimed_at`, `sent_at`, `last_error`). A `PgFlow` sweep job checks open `:human` sessions whose earliest unanswered customer message exceeds `unanswered_reminder_minutes` (when `admin_alert_email` is configured) and sends one reminder email via `GoodBase.EmailTemplates` without double-sending.

### Anonymous identity, email capture, and login merge

1. **Visitor cookie (`GoodBase.SupportWeb.VisitorCookiePlug`)**:
   - Registered via `config :goodbase_web, :browser_plugs, support_visitor: GoodBase.SupportWeb.VisitorCookiePlug`.
   - For signed-out visitors, reads and verifies the signed cookie `_goodbase_support_visitor` (`Plug.Crypto.verify/4` with `Endpoint` secret, `HttpOnly`, `SameSite=Lax`, `Secure` in prod, 180-day TTL). If absent or invalid, generates a 32-byte URL-safe token, writes the signed cookie, and puts the verified token in the Phoenix session under `"support_visitor_token"`.
   - For signed-in users, does not mint a new cookie; if an old `_goodbase_support_visitor` cookie still exists, deletes it after the login merge runs.
2. **Anonymous display name and email capture**:
   - New anonymous sessions get a deterministic friendly label derived from `visitor_token_hash` (for example `"Visitor #4821"` or a word-pair pseudonym).
   - Visitors can provide an email at any time in the widget (soft prompt after their first message if no human has replied yet).
   - **Creating a ticket from an anonymous chat requires an email**: clicking "Create ticket" prompts for email inline when `visitor_email` is blank, and the Grok bot's `create_support_ticket` tool returns `%{status: "email_required"}` so Grok asks for the email first.
3. **Automatic merge on sign-in (`GoodBase.Support.Identity`)**:
   - `GoodBase.Support.Application.start/2` attaches a telemetry handler to `[:goodbase_web, :user_auth, :logged_in]` (wrapped in `try/rescue` + warning log so errors never break login or detach the handler).
   - Reads `_goodbase_support_visitor` from `conn.req_cookies`, hashes it, and in one transaction attaches matching anonymous `support_sessions` (`user_id IS NULL`) and `support_tickets` (`requester_user_id IS NULL`) to `user.id` (also matching any anonymous tickets whose `lower(requester_email) == lower(user.email)` when `user.confirmed_at != nil`).
   - When a signed-in user later opens the widget inside an account (`/dashboard/accounts/:account_slug/...`), active sessions with `account_id == nil` can adopt `current_account.id`.
4. **Impersonation guard**:
   - When `Scope.impersonating?(scope)` is true, `WidgetLive` does not render, and every customer-side context write (`start_session/2`, `send_customer_message/3`, `create_ticket/2`, `reply_to_ticket/3`) returns `{:error, :impersonating}`.

### Optional GoodAnalytics enrichment

`GoodBase.Support.VisitorContext` is a two-callback behaviour:

```elixir
@callback fetch(%{
            cookies: map(),
            user: GoodBase.Accounts.User.t() | nil,
            account: GoodBase.Accounts.Account.t() | nil
          }) :: {:ok, %{optional(:ga_visitor_id) => Ecto.UUID.t(), context: map()}} | :skip

@callback track(event_name :: String.t(), metadata :: map(), context :: map()) :: :ok
```

A built-in `GoodBase.Support.VisitorContext.GoodAnalytics` adapter requires no compile-time dependency: it checks `Code.ensure_loaded?(GoodAnalytics)`, calls `GoodAnalytics.resolve_visitor/2` using `_ga_good` / `_ga_anon` cookies (read-only; never triggers merges, avoiding GoodAnalytics' upstream merge-index bug), and extracts landing page, referrer, UTM parameters, device/browser, and country into `support_sessions.visitor_context`. Every call is wrapped in `try/rescue` with a timeout so analytics errors never affect chat.

### Pluggable responder architecture and built-in Grok adapter

#### Behaviour: `GoodBase.Support.Responder`

```elixir
defmodule GoodBase.Support.Responder do
  alias GoodBase.Support.{Message, Session, Ticket}

  @type context :: %{
          session: Session.t(),
          messages: [Message.t()],
          tickets: [Ticket.t()],
          account: GoodBase.Accounts.Account.t() | nil,
          user: GoodBase.Accounts.User.t() | nil,
          on_chunk: (String.t() -> :ok),
          opts: keyword()
        }

  @type action ::
          {:reply, body :: String.t(), metadata :: map()}
          | {:create_ticket, ticket_attrs :: map(), reply_body :: String.t(), metadata :: map()}
          | {:handoff, reason :: String.t(), reply_body :: String.t(), metadata :: map()}
          | :noop

  @callback respond(Message.t(), context()) :: {:ok, action()} | {:error, term()}
end
```

A product can swap in any module implementing `GoodBase.Support.Responder`: the built-in Grok adapter, an adapter wrapping a `goodbase_routines` Jido agent, a custom Anthropic/OpenAI client, or an external webhook bot.

#### Optional product context provider: `GoodBase.Support.ResponderContext`

So a user app can tailor the bot without editing `goodbase_support`, an optional behaviour (`config :goodbase_support, :responder_context_provider, MyApp.SupportBotContext`) provides:
- `system_prompt_addendum(session, user, account) :: String.t()` (product docs, plan tier, account summary)
- `extra_tools(session, user, account) :: [tool_spec()]` (read-only domain tools the Grok adapter can execute during a turn)

#### Execution lifecycle, streaming, and human takeover

1. `Support.send_customer_message/3` persists the customer message, updates `last_message_at` and `last_customer_message_at`, sets `status: :waiting_on_support`, and broadcasts `{:message_created, message}` on `"support:session:#{session.id}"` (public) and `"support:admin:sessions"`.
2. `Support.ResponderRunner` decides whether to invoke the bot:
   - Responder module is configured and enabled (`bot_enabled: true`, and if a feature flag name is configured, `GoodBase.FeatureFlags.enabled?(flag, scope_or_account)`).
   - `session.responder_mode == :bot`.
   - For anonymous sessions: `allow_anonymous_bot: true` and `session.bot_turn_count < max_anonymous_bot_turns` (default `10`). Reaching the cap triggers an automatic `:handoff` to `:human` with a friendly message and an admin alert.
3. Execution runs in a supervised task under `GoodBase.Support.ResponderTaskSupervisor`, coordinated by a per-session `Registry` (`GoodBase.Support.ResponderRegistry`):
   - At most one responder task runs per `session_id`. If a second customer message arrives mid-generation, the runner marks the session for one follow-up pass after the current turn or cancels the stale run.
   - Streaming chunks invoke `on_chunk.(delta)`, which broadcasts `{:bot_stream_chunk, stream_id, delta}` on `"support:session:#{session.id}"`. Neither the widget nor the admin view writes partial chunks to the database.
4. **Atomic commit with human-takeover guard**:
   - Before persisting the bot's output, `ResponderRunner` locks the session row (`FOR UPDATE`) and checks `session.responder_mode == :bot` and that no newer admin message arrived during generation.
   - If an admin replied or clicked "Take over" while Grok was thinking, the bot output is discarded (`:noop`) and `{:bot_stream_end, stream_id}` clears the transient indicator.
   - Otherwise, within one transaction:
     - Increments `bot_turn_count`.
     - For `{:reply, body, meta}`: inserts `:bot` message and sets `status: :waiting_on_customer`.
     - For `{:create_ticket, attrs, reply_body, meta}`: inserts `support_tickets` (`source: :chat_bot`, `session_id: session.id`), inserts a `:system` message (`metadata: %{"event" => "ticket_created", "ticket_id" => ..., "ticket_number" => ...}`), inserts the `:bot` reply, logs `support_ticket.created` in `GoodBase.Audit`, and enqueues notifications/emails.
     - For `{:handoff, reason, reply_body, meta}`: flips `responder_mode` to `:human`, inserts a `:system` handoff event and the `:bot` reply, logs `support_session.handed_off`, and sends the admin alert email.
5. **Failure handling**: On HTTP error or timeout (`timeout_ms`, default `30_000`), `ResponderRunner` emits `[:goodbase_support, :responder, :exception]`, broadcasts `{:bot_stream_end, stream_id}`, and optionally posts a concise fallback message or hands off to `:human` based on `on_responder_error: :handoff | :notify_error`.

#### Built-in `GoodBase.Support.Responders.Grok`

- Uses `Req` against `base_url <> "/chat/completions"` (default `https://api.x.ai/v1`, configurable model such as `"grok-4-fast-non-reasoning"`, bearer auth via `XAI_API_KEY`). Because it speaks the standard OpenAI-compatible chat-completions + tool-calling SSE protocol, it works with xAI Grok and any compatible endpoint.
- Passes the last N public messages (default `30`), system prompt (default + optional `ResponderContext` addendum), and three built-in tools:
  - `create_support_ticket`: parameters `subject`, `description`, `priority`. If the session is anonymous with no `visitor_email`, returns `%{ok: false, reason: "email_required"}` to the model so Grok asks the visitor for their email before calling the tool again.
  - `capture_visitor_email`: parameters `email`, `name` (optional). Validates and stores `visitor_email` on the session so Grok can collect an email and file a ticket cleanly in conversation.
  - `escalate_to_human`: parameter `reason`. Ends the bot loop and returns `{:handoff, reason, reply_body, meta}`.
- Runs up to `max_tool_rounds` (default `3`) before returning the final assistant reply.
- Accepts `req_options: []` in config so tests plug in `Req.Test` for deterministic SSE streaming, tool-call round-trips, timeouts, and error responses.

### Permissions, notifications, email templates, audit, and debug log

#### Permissions (`GoodBase.Support.Permissions`, `GoodBase.Authorization.Feature`, key `"support"`)

| Permission | Description | Default roles |
| --- | --- | --- |
| `support:view` | View your own support chats and tickets in this account | admin, member |
| `support:create` | Start support chats, reply, and create support tickets | admin, member |
| `support:manage` | View and reply to all support tickets and chats for this account | admin |

Account owners receive all three automatically. Admin `/admin/support/*` pages require `superadmin` via `admin_scope`, independent of account roles.

#### Notifications (`GoodBase.Support.Notifications`, `GoodBase.Notifications.Source`, key `"support"`)

| Kind | Sent to | Permission | `in_app` | `email` |
| --- | --- | --- | --- | --- |
| `support:ticket_replied` | Account ticket requester when an admin posts a public reply | `support:view` | immediate | immediate |
| `support:ticket_status_changed` | Account ticket requester when status becomes `:resolved` or `:closed` | `support:view` | immediate | digest |

`render/2` re-checks access with the reader's scope and returns `path: "/dashboard/accounts/#{account.slug}/support/tickets/#{ticket_id}"` (or `nil` if the ticket no longer exists or access was revoked).

#### Email templates (`GoodBase.Support.EmailTemplates`, `GoodBase.EmailTemplates.Source`, key `"support"`)

Templates under `apps/goodbase_support/priv/email_templates/`:
- `support:ticket_created`: confirmation to requester with formatted ticket number (`SUP-1001`) and subject.
- `support:ticket_reply`: sent to anonymous or no-account requesters when an admin posts a public reply (account members receive this through `GoodBase.Notifications` so they never get duplicate emails).
- `support:ticket_resolved`: sent to anonymous or no-account requesters when a ticket is resolved.
- `support:admin_alert`: sent to `admin_alert_email` on new ticket creation, bot-to-human handoff, or unanswered chat reminder, with a direct link to `/admin/support/...`.

#### Audit log and telemetry

- `GoodBase.Audit.log/4` records `support_ticket.created`, `support_ticket.updated`, `support_ticket.assigned`, `support_ticket.status_changed`, `support_session.taken_over`, `support_session.handed_off`, and `support_session.closed` inside their Ecto transactions.
- Telemetry events (`[:goodbase_support, ...]`) for session creation, messages, tickets, responder runs (`:start | :stop | :exception` with duration and token counts), and rate-limit rejections are registered with `GoodBase.DebugLog.register/1` in `GoodBase.Support.Application.start/2` (redacting `api_key`, `visitor_token`, and `authorization`).

### Routes and UI surfaces

`GoodBase.SupportWeb.Router` uses `GoodBaseWeb.BrowserRouter` and defines both `account_scope` and `admin_scope`:

```elixir
defmodule GoodBase.SupportWeb.Router do
  use GoodBaseWeb.BrowserRouter

  account_scope GoodBase.SupportWeb do
    live "/support", DashboardSupportLive.Index, :index
    live "/support/tickets/new", DashboardSupportLive.Index, :new_ticket
    live "/support/tickets/:id", DashboardSupportLive.TicketShow, :show
  end

  admin_scope GoodBase.SupportWeb.Admin do
    live "/support", TicketsLive.Index, :index
    live "/support/tickets/new", TicketsLive.Index, :new
    live "/support/tickets/:id", TicketsLive.Show, :show
    live "/support/chats", ChatsLive.Index, :index
    live "/support/chats/:id", ChatsLive.Show, :show
  end
end
```

#### 1. Sticky floating chat widget (`GoodBase.SupportWeb.WidgetLive`)

- Mounted via `config :goodbase_web, :root_body, support: {GoodBase.SupportWeb.Widget, :launcher}`. Skipped when `conn.request_path` starts with `"/admin"` or `Scope.impersonating?(current_scope)`.
- **Closed state**: bottom-right button (`aria-label="Open support chat"`) with an unread indicator dot when a new public message arrives while minimized.
- **Open state**: compact panel docked bottom-right (full-width sheet below `sm`), built with `GoodBaseWeb.Components.Conversation` (`<.message>`, `<.bubble>`) over a LiveView stream (`phx-update="stream"`):
  - Header shows title, responder status badge (`AI assistant` / `Human support`), "Create ticket" action, and close button.
  - Linked ticket strip shows any tickets created from this session (`SUP-1001` + `<.status_badge>`), linking signed-in users to their dashboard ticket page.
  - Live bot streaming renders a single transient `<.bubble variant="ghost">` that swaps cleanly for the persisted `<.message>` row on completion.
  - Inline email form appears softly for anonymous visitors (or blocks ticket creation until submitted).
  - Switching sessions or starting a new chat after a session is closed stays inside the widget.

#### 2. Customer dashboard pages (`/dashboard/accounts/:account_slug/support`)

- Linked via `config :goodbase_web, :dashboard_nav` (`permission: "support:view"`).
- `DashboardSupportLive.Index`:
  - Two views via tabs/sub-filters: **Tickets** (`<LiveFilter.bar>` by status, priority, search; `<.table>`; "New ticket" `<.editor_dialog>` gated by `support:create`) and **Recent chats** (list of the member's sessions with link to reopen in the widget).
  - Members with `support:manage` see all tickets for the account; members with only `support:view` see tickets where `requester_user_id == @current_scope.user.id`.
- `DashboardSupportLive.TicketShow`:
  - Shows ticket metadata (`number`, status, priority, linked chat indicator), public replies and status events rendered with `<.message>` and `<.timeline>`, and a reply form (when status is not `:closed` and `support:create` is held). Never queries or assigns `:internal` entries.

#### 3. Admin console (`/admin/support`)

- Linked via `config :goodbase_web, :admin_nav, support: [label: "Support", path: "/admin/support"]`.
- Uses `<Layouts.admin flash={@flash} current_scope={@current_scope} title="..." active={:support}>` with top-level sub-navigation switching between **Tickets** (`/admin/support`) and **Live chats** (`/admin/support/chats`).
- **`Admin.TicketsLive.Index`**:
  - `<.stats>` strip: Open tickets, Waiting on support, Urgent, Active chats needing human.
  - `<LiveFilter.bar>` filtering on `status`, `priority`, `source`, `assigned_admin_id`, `account_id`, and `subject` text search.
  - `<.table>` of tickets with `"New ticket"` `<.editor_dialog>` (choose an existing user/account or enter `requester_email`, set `subject`, `description`, `priority`, `assigned_admin_id`).
- **`Admin.TicketsLive.Show`**:
  - Main column: ticket description, chronological `<.message>` + `<.timeline>` stream of public replies, internal notes (styled with `<.bubble variant="outline">` and an `Internal` `<.tag>`), and status/assignment changes. Reply form includes a Public vs. Internal note switch.
  - Side panel: status, priority, and assignee controls (all updating via optimistic-locked transitions), requester & account info (linking to `/admin/users`), optional GoodAnalytics visitor context card, and collapsible linked chat transcript (when `session_id != nil`, linking to `/admin/support/chats/:session_id`).
- **`Admin.ChatsLive.Index` and `Admin.ChatsLive.Show`**:
  - Live list subscribed to `"support:admin:sessions"` via `GoodBase.PubSub`, filterable by `status` and `responder_mode` (`:bot` / `:human`).
  - Chat detail view renders live messages (including live bot streaming chunks and internal notes), composer with Public / Internal toggle, **"Take over from bot"** / **"Hand back to bot"** button, **"Create ticket from chat"** `<.editor_dialog>` (prefilled with requester/account/session context and an optional summary, creating a linked `source: :chat_admin` ticket and posting a `:system` card in the chat), and **"Close chat"** / **"Reopen chat"** actions.
  - Side panel displays requester identity, account, starting page, linked tickets list, and optional GoodAnalytics context.

### Turning it on

Nothing activates until configured. Upstream `app/config/config.exs` ships these lines commented out (and `app/config/test.exs` sets the web hook keys to `false` so other apps' tests run without `goodbase_support` loaded, while `apps/goodbase_support/test/test_helper.exs` enables them):

```elixir
# app/config/config.exs
config :goodbase_support, ecto_repos: [GoodBase.Repo]

config :goodbase_web, :browser_router, support: GoodBase.SupportWeb.Router
config :goodbase_web, :browser_plugs, support_visitor: GoodBase.SupportWeb.VisitorCookiePlug
config :goodbase_web, :root_body, support: {GoodBase.SupportWeb.Widget, :launcher}

config :goodbase_web, :admin_nav,
  support: [label: "Support", path: "/admin/support"]

config :goodbase_web, :dashboard_nav,
  account: [
    items: [
      support: [
        label: "Support",
        icon: "hero-lifebuoy",
        path: "/dashboard/accounts/:account_slug/support",
        permission: "support:view"
      ]
    ]
  ]

config :goodbase, GoodBase.Authorization, features: [GoodBase.Support.Permissions]
config :goodbase, GoodBase.Notifications, sources: [GoodBase.Support.Notifications]
config :goodbase, GoodBase.EmailTemplates, sources: [GoodBase.Support.EmailTemplates]

# Optional: enable Grok bot (API key set in runtime.exs from XAI_API_KEY)
config :goodbase_support,
  bot_enabled: false,
  allow_anonymous_bot: true,
  max_anonymous_bot_turns: 10,
  admin_alert_email: nil,
  unanswered_reminder_minutes: 10,
  visitor_context: GoodBase.Support.VisitorContext.GoodAnalytics,
  responder: [
    module: GoodBase.Support.Responders.Grok,
    base_url: "https://api.x.ai/v1",
    model: "grok-4-fast-non-reasoning",
    max_tool_rounds: 3,
    timeout_ms: 30_000,
    stream: true
  ]
```

In `app/config/runtime.exs`:
- Read `XAI_API_KEY` into `config :goodbase_support, :responder, api_key: ...` when present, and `SUPPORT_BOT_ENABLED` / `SUPPORT_ADMIN_ALERT_EMAIL` for runtime toggles. Never raise on startup when `XAI_API_KEY` is unset unless `bot_enabled: true` is explicitly configured with the Grok responder.

### Removing it

Delete `apps/goodbase_support`, remove the config lines referencing `goodbase_support` or `GoodBase.Support*` in `config.exs`, `dev.exs`, `test.exs`, and `runtime.exs`, and recompile. No external dependencies need unlocking, and `goodbase` and `goodbase_web` compile unchanged. Existing `support_*` tables in a database can stay or be dropped in a product migration.

### Testing

Targeted tests aimed at real failure modes:

- **Authorization and isolation**:
  - A member with `support:view` sees only their own account tickets and gets `{:error, :not_found}` for another member's ticket; a member with `support:manage` sees all tickets for their account and never another account's.
  - Non-superadmins get 404 on every `/admin/support/*` route.
  - Internal messages and internal ticket notes never appear in customer LiveViews, customer context queries, or customer PubSub broadcasts.
  - An impersonating scope cannot send chat messages or create tickets.
- **Anonymous continuity and merge**:
  - A signed-out visitor chats through `WidgetLive`, reloads, and sees the same transcript via `_goodbase_support_visitor`.
  - Creating a ticket anonymously fails without an email, succeeds after email capture, and links to the session.
  - Logging in merges the visitor's anonymous sessions and tickets onto `user.id` and exposes them in `/dashboard/accounts/:account_slug/support`.
- **Bot responder and human takeover (via `Req.Test`)**:
  - Streaming SSE chunks broadcast live to `WidgetLive` and `Admin.ChatsLive.Show` and persist one final `:bot` message.
  - Grok calling `create_support_ticket` without a visitor email receives `email_required`, prompts the user, captures email via `capture_visitor_email`, and creates a linked `source: :chat_bot` ticket with a `:system` card.
  - Grok calling `escalate_to_human` flips `responder_mode` to `:human` and enqueues an admin alert email.
  - An admin replying or clicking "Take over" while a bot task is in flight causes the bot task to discard its reply and never write a `:bot` message after takeover.
  - Exceeding `max_anonymous_bot_turns` hands off automatically; exceeding per-IP rate limits returns `{:error, :rate_limited}`.
- **Optionality**:
  - `VisitorContext.GoodAnalytics` cleanly returns `:skip` when GoodAnalytics is absent or raises, without failing chat creation.
  - Deleting `apps/goodbase_support` leaves `apps/goodbase` and `apps/goodbase_web` compiling cleanly (verified during build).
- **UI verification**:
  - Verify `WidgetLive` (closed, open, streaming, email capture), `DashboardSupportLive`, and `Admin.{TicketsLive,ChatsLive}` in light and dark themes at desktop and 400px widths using `verify-goodbase`, plus `mix precommit`.

## Left to the builder

- Sequencing with the GoodAnalytics branch (`T-8b402c64-cf43-4c27-9869-7e2478e9f3b3`): either rebase onto its `1342f5d` hooks commit or cherry-pick/implement the shared `goodbase_web` hooks (`browser_router` list, `browser_plugs`, `logged_in` telemetry event) alongside `root_body`.
- Exact migration timestamp ordering relative to `apps/goodbase_analytics/priv/repo/migrations/`.
- Whether `Admin.TicketsLive.Index` and `Admin.ChatsLive.Index` share a top sub-nav component inside `GoodBase.SupportWeb.Admin` (kept local to the feature per `DESIGN.md`).
- Exact wording of the default Grok system prompt and Liquid email templates.
