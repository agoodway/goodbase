# Support

`apps/goodbase_support` is optional. It adds a sticky LiveView support chat
widget (for both anonymous visitors and signed-in users), a customer ticket
portal under `/dashboard/accounts/:account_slug/support`, a superadmin console
under `/admin/support` and `/admin/support/chats`, email notifications with
editable Liquid templates, unanswered-chat reminder jobs, and an optional AI
responder with a built-in xAI Grok adapter (`Req`).

### Turning it on

The Support block in `config/config.exs` enables it out of the box (merge
`features:` and `sources:` if you already list your own) and `mix ecto.migrate`
creates its tables:

```elixir
config :goodbase, GoodBase.Authorization, features: [GoodBase.Support.Permissions]
config :goodbase, GoodBase.Notifications, sources: [GoodBase.Support.Notifications]
config :goodbase, GoodBase.EmailTemplates, sources: [GoodBase.Support.EmailTemplates]

config :goodbase, :extra_storage_uploaders,
  support_screenshots: GoodBase.Support.Storage.Screenshots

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
| `support:view` | Admin, Member | View own tickets and chat history |
| `support:create` | Admin, Member | Open tickets and reply to own tickets |
| `support:manage` | Admin | View and reply to all tickets in the account |

### Anonymous chat and login merge

`GoodBase.SupportWeb.VisitorCookiePlug` issues a signed `HttpOnly` cookie
(`_goodbase_support_visitor`) so anonymous visitors keep their chat session
across page navigation. When the visitor signs in or confirms their email,
`GoodBase.Support.Identity` handles `[:goodbase_web, :user_auth, :logged_in]`
and attaches their anonymous chat sessions and tickets to their user and
default account.

### Tickets and `/admin/support`

Tickets can be created from the widget (inline email capture for anonymous
visitors), from `/dashboard/accounts/:account_slug/support`, or by superadmins
at `/admin/support` (standalone or promoted from any live chat session).
Superadmins can post public replies or internal notes; internal notes stay on
separate `:internal` PubSub topics and are never returned to customer views.
Set `SUPPORT_ADMIN_ALERT_EMAIL` to receive immediate new-chat/ticket alerts and
unanswered-chat reminders (default 10 minutes, configurable via
`unanswered_reminder_minutes:`). All four email templates (`support:ticket_created`,
`support:ticket_reply`, `support:ticket_resolved`, `support:admin_alert`)
can be customised at `/admin/templates`.

### AI bot (Grok) and custom responders

By default, chats route directly to humans (`bot_enabled: false`). To enable
the built-in xAI Grok responder, configure `:responder` in `config/config.exs`
and set `SUPPORT_BOT_ENABLED=true` and `XAI_API_KEY` in the environment:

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

Grok streams replies live to the widget and can call built-in tools
(`create_support_ticket`, `capture_visitor_email`, `escalate_to_human`).
Superadmins can take over a chat from the bot at any time; takeover cancels any
in-flight reply before it is persisted. Use [Support hooks](#support-hooks)
to contribute product instructions or observe account chat and ticket creation.
For executable tools or fallback instructions, implement `GoodBase.Support.ResponderContext`
and configure `responder_context_provider: MyApp.SupportContext`. To use another
LLM or bot backend, implement `GoodBase.Support.Responder`.

### Optional GoodAnalytics context

If `GoodAnalytics` is present in the umbrella, `GoodBase.Support.VisitorContext.GoodAnalytics`
automatically enriches newly created chats with referrer, UTM parameters, and
recent pages (read-only, via `Code.ensure_loaded?/1`). Implement
`GoodBase.Support.VisitorContext` and set `visitor_context:` to supply custom
context instead.

### Removing it

If you do not need support, delete `apps/goodbase_support` and remove the
support config lines from `config/config.exs` and `config/test.exs`. Nothing in
`goodbase` or `goodbase_web` depends on it.

## Support hooks

Support registers four host hooks at version 1. Register handlers through
[GoodBase.Hooks](../extensibility/hooks.md) in `config/user_app.exs`.

| Key | Kind | Input | Scope |
| --- | --- | --- | --- |
| `support.chat.started` | emit | `session_id` | Account |
| `support.ticket.created` | emit | `ticket_id` | Account |
| `support.responder.account.prompt` | contribute | `session_id` | Account |
| `support.responder.installation.prompt` | contribute | `session_id` | No account |

Account events are staged when a record is first inserted, including tickets
opened by the bot. A staging failure rolls back the write. Reopening an existing
chat does not stage another start. Configure [live or durable delivery](../extensibility/hooks-delivery.md)
for event handlers. The account ID is on the event. Use it when looking up the
record. Messages, visitor details and cookies stay out of the payload.

Registering an observer replaces `VisitorContext.track/3` for that account
event. Unscoped milestones and events with no observer keep best-effort
tracking. `VisitorContext.fetch/1` still handles visitor enrichment.

The built-in responder selects one prompt key from the saved session's
account. Each callback receives `%{"session_id" => id}` and returns
`{:ok, [%{"text" => "Use the customer's selected language."}]}` or
`{:ok, []}`. The responder joins nonempty sections in hook priority order.
Only supply trusted instructions safe to send to the model. If no sections
are available, the responder uses the configured
`ResponderContext.system_prompt_addendum/3` fallback. Keep executable tools
in `ResponderContext.extra_tools/3`.
