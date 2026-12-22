# GoodBase.Webhooks

Optional. Delivers your app's events to each account's webhook endpoints (signed
per Standard Webhooks, with retries, a delivery log, and redelivery) and
receives verified inbound webhooks into a durable inbox processed by your
handler modules or Jido actions.

Turning either half on, declaring sources or inbound handlers, using Jido
actions as handlers with service account grants, verifying signatures, and
removing the app are covered in "Webhooks" in the
[umbrella README](../../README.md#webhooks). Optional upstream apps register
inbound handlers under `config :goodbase_webhooks, :extra_inbound_handlers`
(a keyword list merged before `handlers:`, where `key: false` suppresses an
entry).

After a leaked `webhooks:manage` key, rotate the endpoint secrets too: revoking
the key does not change secrets it could reveal.

## Plugin receivers

Admit the package through the [host adapter](../../docs/plugins.md#activation-authority).
Declare the receiver once in `extensions/0`. Adding it to `handlers:` as well
causes a duplicate-key error. Explicit handlers remain independent. See the
[synthetic fixture](../goodbase/test/fixtures/plugins/acme_events/fixture.exs)
for signed built-in and custom examples.

Handler scope bounds data ownership. Only installation admissions can expose
an installation receiver, managed by a superadmin. A dual-scope handler on
an account or managed admission appears only for eligible accounts. Always
derive the target from the endpoint. Never trust an account ID in the body.
Account users need normal inbound webhook permissions even if the host manages
activation. Plugin managers see disable impact only with webhook visibility.

Use endpoint creation, reveal and rotation for encrypted signing secrets.
Verify exact raw bytes with the active secrets, including the previous secret
during overlap. Declare custom credentials in `sensitive_headers:` for
case-insensitive removal before storage. Return `{:error, :invalid_payload}`
from metadata extraction for invalid envelopes. Keep verification, metadata
and challenges free of writes and external calls.

Contributions run trusted local code in the worker transaction. Review for
external effects and unsafe logging before admission. Contributed Jido actions
are unsupported. Use a durable unique receipt keyed by account and external
event ID, or a separate installation namespace for global events. Commit the
receipt with the local effect. Inbox deduplication covers one endpoint during
retention. Another endpoint, manual replay or later redelivery after retention
can repeat the same business event. Return `:ignore` for unsupported types.

Turning off an endpoint stops intake. Disabling the plugin also retires queued
work and replay. Inspect retained endpoints and attempts, and monitor
`[:goodbase_webhooks, :inbound, :rejected]` and
`[:goodbase_webhooks, :inbound, :attempt, :stop]`. Restore compatible activation
to resume intake on enabled endpoints. Recreate or explicitly migrate an
endpoint after ownership or contract changes. A reused key cannot claim it.
