# GoodBase payments (`goodbase_payments`)

GoodBase payments is an opt-in account billing app for GoodBase. It supports Stripe hosted Checkout, Stripe Customer Portal deep links using `flow_data`, multi-currency Prices with `currency_options` and Adaptive Pricing, Stripe v2 thin events through `apps/goodbase_webhooks`, metered usage reporting from `GoodBase.Usage`, one-time orders, and an idempotent prepaid credits ledger.

## Enabling

Add `:goodbase_payments` to `app/user_apps.exs`:

```elixir
[include: [:goodbase_payments]]
```

Then run migrations from `app/` with the same app selection:

```sh
mix ecto.migrate
```

When `:goodbase_payments` is active outside `:test`, upstream `app/config/config.exs` registers the billing integration automatically. It registers the `billing:view` and `billing:manage` permissions, billing notifications, email templates, and lifecycle hooks (`accounts.delete`, `accounts.member.invite`, `accounts.member.unlock`, and membership observers). It also registers the `stripe` inbound webhook handler, the PgFlow jobs (`payments_reconcile`, `payments_seat_sync`, `payments_usage_report`), the browser routes (`/dashboard/accounts/:account_slug/billing` and `/dashboard/accounts/:account_slug/billing/return`), the dashboard user-menu Billing link, the top-bar dunning banner, and the `/admin/accounts/:id?section=billing` superadmin panel.

If you restrict `GOODBASE_WORKLOADS` per node, include `goodbase_payments` on nodes that run PgFlow workers.

## Plan, product, and credit catalog

Declare plans, one-time products, credit packs, and checkout policies in `app/config/user_app.exs`. Reference prices by Stripe lookup keys instead of environment-specific price IDs so the same configuration works in sandbox and live modes.

```elixir
config :goodbase_payments, GoodBase.Payments,
  free_plan: "free",
  default_currency: "usd",
  currencies: ["usd", "eur", "gbp"],
  plans: [
    free: [name: "Free", profile: "standard"],
    team: [
      name: "Team",
      profile: "pro",
      prices: [base: "team_monthly", seat: "team_seat_monthly"],
      annual: [base: "team_yearly", seat: "team_seat_yearly"],
      seats: :auto,
      proration_behavior: "create_prorations",
      trial_days: 14
    ],
    scale: [
      name: "Scale",
      profile: "scale",
      prices: [
        base: "scale_monthly",
        seat: "scale_seat_monthly",
        metered: [exports: "exports_overage"]
      ],
      seats: :capped
    ],
    enterprise: [name: "Enterprise", profile: "enterprise", contact: "sales@example.com"],
    legacy_starter: [
      name: "Legacy Starter",
      profile: "starter",
      prices: [base: "legacy_starter_monthly"],
      hidden: true
    ]
  ],
  products: [
    starter_pack: [
      name: "Starter Pack",
      price: "credits_500_once",
      credits: 500,
      bonus_credits: 50
    ],
    onboarding: [
      name: "White-Glove Onboarding",
      price: "onboarding_once"
    ]
  ],
  credits: [
    low_balance_threshold: 100
  ],
  checkout: [
    automatic_tax: true,
    tax_id_collection: true,
    allow_promotion_codes: true
  ],
  past_due_grace_days: 7
```

Key behaviors:

- **Plan to profile mapping.** Syncing a subscription assigns the plan's `profile` through `GoodBase.AccountProfiles.assign_system/3` inside the same database transaction. Operator locks and temporary overrides in `/admin/account-profiles` still take precedence over system assignments.
- **Seat modes.** Setting `seats: :auto` syncs unlocked human `AccountUser` counts, including the owner and excluding service accounts, to the `:seat` subscription item through `GoodBase.Payments.SeatSyncJob`. Setting `seats: :capped` blocks `accounts.member.invite` and `accounts.member.unlock` with `{:error, :seat_limit_reached}` once unlocked seats reach the purchased quantity.
- **Hidden plans and products.** Keep grandfathered entries with `hidden: true` so existing subscribers and orders still resolve without appearing in new checkout pickers.
- **Missing lookup keys.** At boot, `GoodBase.Payments.PriceCache` fetches all configured lookup keys with `expand[]=data.currency_options`. Missing keys log an error and disable checkout only for the affected plan or product instead of crashing startup.

## Runtime environment

`app/config/runtime.exs` reads these environment variables only when `:goodbase_payments` is enabled:

| Variable | Required | Notes |
| --- | --- | --- |
| `STRIPE_SECRET_KEY` | Yes | Restricted key (`rk_test_...` or `rk_live_...`). Never use an unrestricted `sk_` key in production. |
| `STRIPE_API_VERSION` | No | Defaults to `"2026-12-16.endive"`. Pinned on both `/v1/*` and `/v2/*` calls. |

Do not store the Stripe webhook signing secret (`whsec_...`) in an environment variable. Store it in the encrypted `goodbase_webhooks` inbound endpoint vault described below.

### Minimum restricted key (`rk_`) permissions

| Stripe resource | Access | Used for |
| --- | --- | --- |
| Customers | Write | Lazy customer creation and refetching customer events |
| Checkout Sessions | Write | Creating hosted subscription and one-time sessions and return sync |
| Customer Portal | Write | Creating `flow_data` portal sessions |
| Subscriptions and Subscription Items | Write | Syncing subscriptions and updating `:auto` seat quantities |
| Invoices | Write | Syncing invoice history and retrying open invoices on card update |
| Prices | Read | Boot-time `PriceCache` refresh (`currency_options`, `tax_behavior`) |
| Payment Intents, Charges, Refunds, Disputes | Read | Syncing one-time orders, receipts, refunds, and disputes |
| Events (Core v2) | Read | Fetching full meter error events and nightly 48-hour reconciliation |
| Billing Meter Events | Write | Reporting hourly and pre-invoice `GoodBase.Usage` deltas for metered plans |
| Event Destinations | Write | `/admin/setup` creating, checking, updating, and pinging the Stripe event destination (skip if you set it up by hand) |

## Stripe Dashboard setup

### 1. Prices and multi-currency

Create one Stripe Price per lookup key in `app/config/user_app.exs`:

- Give every Price the same base `default_currency`, such as `usd`, and set explicit `currency_options` for every other currency listed in `:currencies`.
- When `checkout: [automatic_tax: true]` is enabled, set `tax_behavior` (`inclusive` or `exclusive`) on both the root price and every currency option. `GoodBase.Payments.PriceCache.refresh/1` logs warnings for any missing `tax_behavior`.
- You can also enable Adaptive Pricing in Stripe to localize beyond your explicit `currencies` list. Manual `currency_options` override Adaptive Pricing for listed currencies.

### 2. Customer Portal

Configure the default Stripe Customer Portal in the Stripe Dashboard:

- Add the active products and prices from your catalog so `subscription_update` deep links can switch plans.
- Enable Payment methods, Billing history, Customer information (including Tax IDs when `tax_id_collection: true`), and Cancellation. Enable Pause if you link to `subscription_pause`.
- GoodBase sends `flow_data.after_completion` so completed portal flows redirect back to `/dashboard/accounts/:account_slug/billing`.

### 3. Stripe Tax and emails

- Configure tax registrations, product tax codes, and thresholds in the Stripe Dashboard. When `automatic_tax: true` is enabled, GoodBase passes `automatic_tax: %{enabled: true}` and `customer_update: %{address: "auto", name: "auto"}` at Checkout. When `tax_id_collection: true` is enabled, GoodBase passes `tax_id_collection: %{enabled: true}`.
- Keep Stripe's successful payment receipts and paid invoice emails turned on.
- Turn off Stripe's failed payment, trial ending, and subscription canceled customer emails. Billing viewers then receive only GoodBase's notifications and editable Liquid templates (`payments:payment_failed`, `payments:trial_ending`, `payments:subscription_ended`, and `payments:low_credits`, editable at `/admin/templates`).

### 4. Billing Meters (metered plans only)

- Create a Stripe Billing Meter whose `event_name` and metered Price `lookup_key` both match the configured value in `plans.<plan>.prices.metered`. For example, `exports: "exports_overage"` uses `"exports_overage"` as both the Price lookup key at Checkout and the `event_name` sent to `POST /v2/billing/meter_events`.
- Attach a graduated metered price, such as a free included tier plus per-unit overage, to the plan. GoodBase aligns metered checkouts without a trial to a UTC first-of-month `billing_cycle_anchor` so Stripe billing cycles reset with `GoodBase.Usage` UTC calendar months.
- `GoodBase.Payments.UsageReporter` reports committed `current` usage, never pending `reserved` units, hourly through `POST /v2/billing/meter_events`. It flushes once more when `v1.invoice.created` arrives during Stripe's draft window.

### 5. Inbound webhook endpoint and Stripe v2 event destination

GoodBase receives thin v2 Core Events (`object: "v2.core.event"`) through `apps/goodbase_webhooks`. `GoodBase.Payments.Setup` creates the receiving endpoint and the Stripe event destination for you, and stores the destination's `whsec_...` signing secret in the endpoint vault, so nobody copies a secret by hand.

Sign in as a superadmin and open `/admin/setup`. The Payments checklist shows, in order:

| Step | Done when | Fix it |
| --- | --- | --- |
| Stripe secret key | `STRIPE_SECRET_KEY` is set | Set the env var and redeploy |
| Stripe prices | Every plan and product lookup key has an active Price | Create the Prices listed in the step (section 1) |
| Stripe inbound webhook endpoint | The receiver plug is configured and an enabled installation endpoint with handler `stripe` exists | Creates the endpoint (blocked until the receiver plug is set, see below) |
| Stripe event destination | A thin destination sends to that endpoint's URL with every subscribed event type, and its `goodbase_secret_check` matches the endpoint's stored secret | Creates the destination and stores its secret, or adds missing event types and leaves the secret alone |
| First Stripe event received | The endpoint has a processed event | Sends a test ping to the destination (offered once the Stripe key is set and the destination step is done) |

Stock config leaves the inbound receiver unmounted, so `/webhooks/in/*` answers `404` and no Stripe event can arrive. Until you add this line to `app/config/user_app.exs` and restart, the endpoint step shows as blocked:

```elixir
config :goodbase_web, :webhook_receiver_plug, GoodBaseWeb.Webhooks.Inbound.Plug
```

Click Fix it on each step from top to bottom. Without a browser, run the same checklist from a shell. It prints the report and performs every step that has a fix, as the named superadmin:

```sh
mix goodbase.setup --only payments --as admin@example.com
# Report only, no changes:
mix goodbase.setup --check --only payments
```

The running app checks prices in its local cache. `bin/setup-check` runs in a separate VM without that cache, so it fetches active prices by lookup key.

The destination check makes one Stripe request, `GET /v2/core/event_destinations?include[0]=webhook_endpoint.url` (without `include`, Stripe returns each destination's URL as `null`), and reruns on the background setup interval. It notices when the destination is deleted, disabled, or misses event types after an upgrade. A `403` from Stripe shows the step as blocked with "Restricted key needs Event Destinations: Write"; add that permission to the restricted key (see the table above). If Stripe returns a partial list and the endpoint isn't on the first page, setup reports an error rather than risk creating a duplicate. Look for the endpoint URL in Stripe Workbench.

Stripe returns a destination's `whsec_...` secret only in its create response, and its API can neither read nor roll it later. So after creating a destination, setup stores the secret on the endpoint and writes `metadata.goodbase_secret_check` on the destination: the lowercase hex HMAC-SHA256 of the destination id, keyed by that secret. A destination that sends to the endpoint's URL without a matching check signs with a secret this app doesn't have, so every event would be rejected with `401`. Examples include one created by another environment pointed at the same URL, one created by hand, or one left over from a run whose response was lost. Setup shows that step as blocked and never repairs, disables, or deletes the destination itself. Delete it in Stripe Workbench, then click Fix it to create a fresh one.

First Stripe event received turns done only when the endpoint has a processed event; Stripe accepting the ping isn't enough. After Fix it, the step reads "Ping sent at ... UTC; waiting for it to arrive" until the event is processed. If it never arrives, look for rejected deliveries under `/admin/inbound-webhooks`.

In `dev`, the destination step is optional because local development forwards events through the Stripe CLI (next section). Override it with `config :goodbase_payments, GoodBase.Payments.Setup, require_event_destination: true`.

#### Manual fallback

When the restricted key can't get Event Destinations Write, set it up by hand:

1. In `/admin/inbound-webhooks`, create an installation endpoint with handler `stripe` and copy its receiver URL (`https://<your-host>/webhooks/in/<token>`).
2. Create a Stripe Event Destination in Workbench or through `POST /v2/core/event_destinations` with:
   - `type`: `"webhook_endpoint"`
   - `event_payload`: `"thin"`
   - `events_from`: `["@self"]`
   - `include`: `["webhook_endpoint.signing_secret"]`, required to read `whsec_...` on creation
   - `webhook_endpoint.url`: the GoodBase receiver URL from step 1
   - `enabled_events`: every type returned by `GoodBase.Payments.Stripe.WebhookHandler.subscribed_event_types/0`:
     - Checkout: `v1.checkout.session.completed`, `v1.checkout.session.expired`, `v1.checkout.session.async_payment_succeeded`, `v1.checkout.session.async_payment_failed`
     - Subscriptions: `v1.customer.subscription.created`, `v1.customer.subscription.updated`, `v1.customer.subscription.deleted`, `v1.customer.subscription.paused`, `v1.customer.subscription.resumed`, `v1.customer.subscription.trial_will_end`
     - Invoices: `v1.invoice.created`, `v1.invoice.paid`, `v1.invoice.payment_failed`, `v1.invoice.payment_action_required`, `v1.invoice.finalized`
     - Customers and payment methods: `v1.customer.updated`, `v1.customer.deleted`, `v1.customer.invoice_settings_changed`, `v1.payment_method.attached`
     - Metered usage: `v1.billing.meter.error_report_triggered`, `v1.billing.meter.no_meter_found`
     - Orders, refunds, and disputes: `v1.charge.refunded`, `v1.refund.created`, `v1.refund.succeeded`, `v1.refund.failed`, `v1.charge.dispute.created`, `v1.charge.dispute.closed`
     - Health check: `v2.core.event_destination.ping`
3. Paste the destination's `whsec_...` secret into the endpoint with Rotate secret. The verifier checks all active vault secrets in constant time, so an overlap window gives zero-downtime rotation.
4. Set the destination's `goodbase_secret_check` metadata so setup can vouch for the secret, or the destination step stays blocked:

   ```sh
   CHECK=$(printf %s "$DESTINATION_ID" | openssl dgst -sha256 -hmac "$WHSEC" | awk '{print $NF}')
   curl https://api.stripe.com/v2/core/event_destinations/$DESTINATION_ID \
     -H "Authorization: Bearer $STRIPE_SECRET_KEY" -H "Stripe-Version: 2026-12-16.endive" \
     --json "{\"metadata\": {\"goodbase_secret_check\": \"$CHECK\"}}"
   ```

5. Trigger a test ping with `POST /v2/core/event_destinations/:id/ping` and confirm a processed entry appears under `/admin/inbound-webhooks`.

`/admin/setup` then shows these steps as done.

## Local development with Stripe CLI

With Stripe CLI v1.51.0 or newer, logged in with `stripe login`, run:

```sh
cd app
mix goodbase.payments.stripe.listen            # uses the only superadmin
mix goodbase.payments.stripe.listen --as admin@example.com
```

The task checks that the receiver plug is configured and reads the CLI's signing secret with `stripe listen --print-secret` before changing anything. It finds the enabled installation endpoint with handler `stripe` (or creates one named "Stripe") and replaces a different secret with no overlap. It then runs `stripe listen --forward-thin-to <endpoint URL> --thin-events "*"` in the foreground until you stop it. Without `--as`, it refuses when there are several superadmins. It fails with a clear message when the `stripe` CLI is missing or older than v1.51.0.

Run `stripe trigger v1.customer.updated`, or any subscribed event, in another terminal to mark First Stripe event received done on `/admin/setup`.

Manual fallback: run `stripe listen --forward-thin-to <endpoint URL> --thin-events "*"` yourself with the endpoint's receiver URL, then paste the printed `whsec_...` into the endpoint with Rotate secret in `/admin/inbound-webhooks`.

Useful sandbox checks:

- **Multi-currency localization.** Check out with Stripe's `+location_XX` email suffixes, such as `buyer+location_FR@example.com` or `buyer+location_JP@example.com`, to verify `currency_options` and zero-decimal formatting.
- **Meter validation errors.** Run `stripe trigger v1.billing.meter.error_report_triggered` and inspect the captured `[:goodbase_payments, :meter, :error]` entry in `/admin/debug-log`.
- **Replay safety.** Replay any processed event from `/admin/inbound-webhooks` and confirm that `payments_*` rows, `account_profile_assignments.revision`, and `payments_credit_balances` do not double-apply.

## Using payments from your product app

### Subscription access and gating

Read local mirrored state instead of calling Stripe on request paths:

```elixir
# Boolean paid-plan access (respects past_due_grace_days)
GoodBase.Payments.access?(account_id)

# Effective plan key (paid plan when active, else configured :free_plan)
GoodBase.Payments.plan_key(account_id)

# Check :active, {:plan, "team"}, [plan: "team"], or [plans: ["team", "scale"]]
GoodBase.Payments.entitled?(account_id, plans: ["team", "scale"])
```

Gate LiveViews or Plug pipelines with `GoodBase.PaymentsWeb.RequireSubscription`. Unentitled requests redirect to `/dashboard/accounts/:account_slug/billing` when the viewer holds `billing:view`, or to `/dashboard/accounts/:account_slug` otherwise:

```elixir
# In a LiveView (after :load_account_context)
on_mount {GoodBase.PaymentsWeb.RequireSubscription, :active}
on_mount {GoodBase.PaymentsWeb.RequireSubscription, plans: ["team", "scale"]}

# In a router pipeline (after :load_account)
plug GoodBase.PaymentsWeb.RequireSubscription, plan: "scale"
```

### Prepaid credits

```elixir
# Current balance (0 if never funded)
GoodBase.Payments.credit_balance(account_id)

# Idempotent deduction (returns {:error, :insufficient_credits} when balance < amount)
GoodBase.Payments.consume_credits(account_id, 25, "export:#{export_id}",
  description: "CSV export"
)

# Promotional grant or manual adjustment
GoodBase.Payments.Credits.grant(account_id, 500, "promo:launch:#{account_id}",
  description: "Launch promo"
)
```

### Permissions and impersonation

- `billing:view` defaults to Owner and Admin. Holders can view billing, invoices, orders, credits, and top-bar dunning alerts.
- `billing:manage` defaults to Owner only. Holders can start Checkout, open Customer Portal, and make one-time purchases.
- User-initiated billing session writes (`Checkout.create_session/3`, `Checkout.complete_return/3`, `Portal.create_session/3`, and `Orders.create_checkout_session/3`) verify `billing:manage` and refuse impersonated scopes. Stripe HTTP calls run outside database transactions so row locks are never held across network I/O.
- Programmatic `GoodBase.Payments.Credits` functions accept an `account_id` and an optional `:actor` for audit logs without user-scope checks. Enforce permissions at your application boundary before exposing credit mutations to end users.
- Superadmin actions in `GoodBase.PaymentsWeb.Admin.AccountBillingComponent` (`resync` and `adjust_credits`) re-verify live superadmin status in PostgreSQL through `GoodBase.FeatureFlags.authorize_superadmin/1` and refuse impersonation.

## Operations, jobs, and observability

### PgFlow jobs

| Queue | Schedule | Purpose |
| --- | --- | --- |
| `:payments_reconcile` | `15 4 * * *` (nightly) | Polls `GET /v2/core/events` over a 48-hour window (chunked at 20 types), feeds unseen events into `WebhookHandler`, and sweeps `:past_due` subscriptions past `past_due_grace_days`. |
| `:payments_usage_report` | `0 * * * *` (hourly) | Reports committed `GoodBase.Usage` deltas to `POST /v2/billing/meter_events` under per-account advisory locks. |
| `:payments_seat_sync` | Event-driven | Syncs `:auto` seat counts to Stripe after `accounts.member.{invited,removed,locked,unlocked}`. |

### Superadmin recovery tools

- **Manual Stripe resync.** Open `/admin/accounts/:id?section=billing` and click Resync from Stripe to run `GoodBase.Payments.Sync.resync_account/2`.
- **Manual credit adjustments.** Use the Adjust credits form on `/admin/accounts/:id?section=billing`. GoodBase audits the adjustment under the superadmin actor and refuses impersonated sessions.
- **Comped plans.** Grant temporary profile overrides in `/admin/account-profiles` with an expiry date instead of creating zero-dollar Stripe subscriptions.
- **Webhook failures.** Permanent webhook errors such as `:livemode_mismatch`, `:unknown_customer`, and `:missing_product_key` appear on `/admin/inbound-webhooks` for inspection and manual replay.

### Telemetry and DebugLog

`GoodBase.Payments.Application` registers these events with `GoodBase.DebugLog` (redacting keys, secrets, and tokenized URLs) and `GoodBaseWeb.Telemetry`:

- `[:goodbase_payments, :stripe, :request, :stop]`
- `[:goodbase_payments, :stripe, :request, :exception]`
- `[:goodbase_payments, :event, :stop]`
- `[:goodbase_payments, :meter, :error]`

## Verification

From `app/`:

```sh
# Payments unit, webhook, LiveView, and design checks
GOODBASE_APPS=all mix test apps/goodbase_payments/test apps/goodbase_web/test/goodbase_web/design/

# Static checks (format, warnings, Credo strict, Doctor, Sobelow, Dialyzer)
GOODBASE_APPS=all MIX_ENV=test mix do compile --warnings-as-errors + format --check-formatted + credo --strict + doctor
GOODBASE_APPS=all MIX_ENV=test mix sobelow --root apps/goodbase_payments --router lib/goodbase/payments_web/router.ex --exit low --skip
GOODBASE_APPS=all MIX_ENV=test mix dialyzer

# Default umbrella isolation (without :goodbase_payments enabled)
mix compile --warnings-as-errors && mix test apps/goodbase/test/goodbase/umbrella_apps_test.exs
```
