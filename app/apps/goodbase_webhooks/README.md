# GoodBase.Webhooks

Optional. Delivers your app's events to each account's webhook endpoints (signed
per Standard Webhooks, with retries, a delivery log, and redelivery) and
receives verified inbound webhooks into a durable inbox processed by your
handler modules.

Turning either half on, declaring sources or inbound handlers, verifying
signatures, and removing the app are covered in "Webhooks" in the
[umbrella README](../../README.md#webhooks).
