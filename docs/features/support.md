# Support

`apps/goodbase_support` is optional. It adds a sticky LiveView support chat
widget for anonymous visitors and signed-in users, a customer ticket portal
under `/dashboard/accounts/:account_slug/support`, a superadmin console under
`/admin/support` and `/admin/support/chats`, email notifications with editable
Liquid templates, unanswered-chat reminder jobs, and an optional AI responder
with a built-in xAI Grok adapter (`Req`).

### Turning it on

The Support block in `config/config.exs` enables the app by default outside
`:test`, and `mix ecto.migrate` creates its tables. It uses keyword-merged
`:extra_*` keys so it never overwrites your product's own `features:` or
`sources:` lists:

```elixir
config :goodbase, :extra_permission_features, support: GoodBase.Support.Permissions
config :goodbase, :extra_notification_sources, support: GoodBase.Support.Notifications
config :goodbase, :extra_email_template_sources, support: GoodBase.Support.EmailTemplates
config :goodbase, :extra_feature_flag_sources, support: GoodBase.Support.FeatureFlagSource

config :goodbase, :extra_storage_uploaders,
  support_screenshots: GoodBase.Support.Storage.Screenshots,
  support_attachments: GoodBase.Support.Storage.Attachments

config :goodbase_web, :extra_browser_routers, support: GoodBase.SupportWeb.Router
config :goodbase_web, :browser_plugs, support_visitor: GoodBase.SupportWeb.VisitorCookiePlug
config :goodbase_web, :root_body, support_widget: {GoodBase.SupportWeb.Widget, :launcher}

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

config :goodbase_web, :admin_nav, support: [label: "Support", path: "/admin/support"]
```

| Permission | Default roles | What it allows |
|------------|---------------|----------------|
| `support:view` | Admin, Member | View own support chats and tickets in the account |
| `support:create` | Admin, Member | Start support chats, reply, and create support tickets |
| `support:paid_reply` | None | Sponsor a metered bot reply for a granted support session |
| `support:manage` | Admin | View and reply to all support tickets and chats in the account |

### Anonymous chat and login merge

`GoodBase.SupportWeb.VisitorCookiePlug` issues a signed `HttpOnly` cookie
(`_goodbase_support_visitor`) so anonymous visitors keep their chat session
across page navigations. When a visitor signs in, `GoodBase.Support.Identity`
handles `[:goodbase_web, :user_auth, :logged_in]` and attaches matching
anonymous chat sessions and tickets (from the visitor cookie, and for confirmed
users, anonymous tickets matching `requester_email`) to that user. When the
user opens or messages that session from an account page, Support attaches the
account to the session.

### Tickets and `/admin/support`

Visitors and members can create tickets from the widget (with inline email
capture for anonymous visitors) or from
`/dashboard/accounts/:account_slug/support`. Superadmins can open standalone
tickets at `/admin/support` or promote any live chat session into a ticket.
Superadmins can post public replies (`visibility: :public`) or internal notes
(`visibility: :internal`). Public replies broadcast to both customer topics
(`support:session:<id>`, `support:ticket:<id>`) and admin topics
(`support:admin:session:<id>`, `support:admin:ticket:<id>`). Internal notes
broadcast only to the admin topics and never appear in customer views.

Set `SUPPORT_ADMIN_ALERT_EMAIL` to receive immediate alerts for new chats and
tickets, along with unanswered-chat reminders after 10 minutes by default
(configurable via `unanswered_reminder_minutes:`). You can edit all four email
templates (`support:ticket_created`, `support:ticket_reply`,
`support:ticket_resolved`, `support:admin_alert`) at `/admin/templates`.

### AI bot (Grok) and custom responders

Chats route directly to humans by default (`bot_enabled: false`). Upstream
`config/config.exs` sets the default xAI Grok responder options shown below. To
turn on the bot, override any options you want in `config/user_app.exs` and set
`SUPPORT_BOT_ENABLED=true` and `XAI_API_KEY` in the environment:

```elixir
config :goodbase_support,
  bot_enabled: false,
  allow_anonymous_bot: true,
  max_anonymous_bot_turns: 10,
  on_responder_error: :handoff,
  responder: [
    module: GoodBase.Support.Responders.Grok,
    model: "grok-4-fast-reasoning",
    system_prompt: "You are a helpful product support assistant."
  ]
```

Grok streams replies live to the widget and can call three built-in tools:
`create_support_ticket`, `capture_visitor_email`, and `escalate_to_human`.
Superadmins can take over a chat from the bot at any time.
`GoodBase.Support.ResponderRunner` commits replies under a `FOR UPDATE` lock
and discards any in-flight bot reply before persistence if a superadmin has
taken over. Use [Support hooks](#support-hooks) to contribute product
instructions or observe account chat and ticket creation. For executable tools
or fallback instructions, implement `GoodBase.Support.ResponderContext` and
configure `responder_context_provider: MyApp.SupportContext`. To use another
LLM or bot backend, implement `GoodBase.Support.Responder`.

### Optional GoodAnalytics context

To enrich newly created chats with GoodAnalytics visitor fields
(`landing_page`, `referrer`, `utm_source`, `utm_medium`, `utm_campaign`,
`device`, `browser`, and `country`), configure the built-in read-only adapter
in `config/user_app.exs`:

```elixir
config :goodbase_support, :visitor_context, GoodBase.Support.VisitorContext.GoodAnalytics
```

The adapter checks `Code.ensure_loaded?/1` at runtime so `goodbase_support`
never depends on `good_analytics`, and it skips enrichment when `GoodAnalytics`
is absent. Implement `GoodBase.Support.VisitorContext` and set
`visitor_context:` to supply custom context instead.

### Removing it

Exclude `:goodbase_support` in `app/user_apps.exs`
(`[exclude: [:goodbase_support]]`) to disable support without editing upstream
files. Upstream `config/config.exs` already guards its support blocks with
`if app_enabled?.(:goodbase_support)`, and `config/runtime.exs` only reads
support environment variables when they are set. If you delete
`apps/goodbase_support` permanently, remove any product config lines in
`config/user_app.exs` that name it. Nothing in `goodbase` or `goodbase_web`
depends on it.

## Support hooks

Support registers four host hooks at version 1. Register handlers through
[GoodBase.Hooks](../extensibility/hooks.md) in `config/user_app.exs`.

| Key | Kind | Input | Scope |
| --- | --- | --- | --- |
| `support.chat.started` | emit | `session_id` | Account |
| `support.ticket.created` | emit | `ticket_id` | Account |
| `support.responder.account.prompt` | contribute | `session_id` | Account |
| `support.responder.installation.prompt` | contribute | `session_id` | No account |

Support stages account events inside the insert transaction when a record is
first created, including tickets opened by the bot. A staging failure rolls
back the write. Reopening an existing chat does not stage another start event.
Configure [live or durable delivery](../extensibility/hooks-delivery.md) for
event handlers. The event carries the account ID so handlers can look up the
record. Messages, visitor details, and cookies stay out of the payload.

Registering an observer replaces `VisitorContext.track/3` for that account
event. Unscoped milestones and events with no observer keep best-effort
tracking, and `VisitorContext.fetch/1` still handles visitor enrichment.

The built-in responder selects the prompt hook key from whether the saved
session has an `account_id`. Each callback receives `%{"session_id" => id}` and
returns `{:ok, [%{"text" => "Use the customer's selected language."}]}` or
`{:ok, []}`. The responder joins nonempty sections in hook priority order.
Supply only trusted instructions safe to send to the model. When no sections
are available, the responder falls back to
`ResponderContext.system_prompt_addendum/3`. Keep executable tools in
`ResponderContext.extra_tools/3`.
