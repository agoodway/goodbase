# GoodBase.Support

Optional. Adds a sticky LiveView support chat widget (anonymous and signed-in),
a customer ticket portal under `/dashboard/accounts/:account_slug/support`, a
superadmin console under `/admin/support`, and an optional AI responder (built-in
xAI Grok via `Req`). See "Support" in the [umbrella README](../../README.md#support).

## Support hooks

Support registers four host hooks at version 1. Register handlers through
[GoodBase.Hooks](../../docs/hooks.md) in `config/user_app.exs`.

| Key | Kind | Input | Scope |
| --- | --- | --- | --- |
| `support.chat.started` | emit | `session_id` | Account |
| `support.ticket.created` | emit | `ticket_id` | Account |
| `support.responder.account.prompt` | contribute | `session_id` | Account |
| `support.responder.installation.prompt` | contribute | `session_id` | No account |

Account events are staged when a record is first inserted, including tickets
opened by the bot. A staging failure rolls back the write. Reopening an existing
chat does not stage another start. Configure [live or durable delivery](../../../docs/hooks-delivery.md)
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
