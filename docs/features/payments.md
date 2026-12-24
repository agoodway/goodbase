# GoodBase Payments (`goodbase_payments`)

Opt-in account billing app for GoodBase, built on Stripe hosted Checkout, Stripe
Customer Portal (`flow_data` deep links), multi-currency Prices
(`currency_options` and Adaptive Pricing), Stripe v2 thin events via
`apps/goodbase_webhooks`, metered usage reporting from `GoodBase.Usage`, one-time
orders, and an idempotent prepaid credits ledger.

## Enabling

Add `:goodbase_payments` to `app/user_apps.exs`:

```elixir
[include: [:goodbase_payments]]
```

Then run migrations from `app/` with the same app selection:

```sh
mix ecto.migrate
```

When active outside `:test`, upstream `app/config/config.exs` automatically
registers the billing permissions (`billing:view`, `billing:manage`),
notifications, email templates, lifecycle hooks (`accounts.delete`,
`accounts.member.invite`, `accounts.member.unlock`, and membership observers),
the `stripe` inbound webhook handler, PgFlow jobs (`payments_reconcile`,
`payments_seat_sync`, `payments_usage_report`), browser routes
(`/dashboard/accounts/:account_slug/billing` and `/billing/return`), the
dashboard user-menu Billing link, the top-bar dunning banner, and the
`/admin/accounts/:id?section=billing` superadmin panel.

If you restrict `GOODBASE_WORKLOADS` per node, include `goodbase_payments` on
nodes that run PgFlow workers.

## Plan, product, and credit catalog

Declare plans, one-time products, credit packs, and checkout policies in
`app/config/user_app.exs`. Prices are referenced by Stripe **lookup keys** rather
than environment-specific price IDs, so the same config works in sandbox and live
modes.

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

- **Plan to profile mapping:** Syncing a subscription assigns the plan's
  `profile` via `GoodBase.AccountProfiles.assign_system/3` inside the same
  transaction. Operator locks and temporary overrides in `/admin/account-profiles`
  continue to win over system assignments.
- **Seat modes:** `:auto` syncs unlocked human `AccountUser` counts (including
  Owner, excluding service accounts) to the `:seat` subscription item via
  `SeatSyncJob`. `:capped` blocks `accounts.member.invite` and
  `accounts.member.unlock` with `{:error, :seat_limit_reached}` once unlocked
  seats reach the purchased quantity.
- **Hidden plans and products:** Keep grandfathered entries with `hidden: true`
  so existing subscribers and orders still resolve without appearing in new
  checkout pickers.
- **Missing lookup keys:** At boot `PriceCache` fetches all configured lookup
  keys with `expand[]=data.currency_options`. Missing keys log an error and
  disable checkout for only the affected plan or product instead of crashing
  startup.

## Runtime environment

Set these environment variables (read in `app/config/runtime.exs` only when
`:goodbase_payments` is enabled):

| Variable | Required | Notes |
| --- | --- | --- |
| `STRIPE_SECRET_KEY` | Yes | Restricted key (`rk_test_...` or `rk_live_...`). Never use an unrestricted `sk_` key in production. |
| `STRIPE_API_VERSION` | No | Defaults to `"2026-12-16.endive"`. Pinned on both `/v1/*` and `/v2/*` calls. |

Do **not** store the Stripe webhook signing secret (`whsec_...`) in an
environment variable; store it in the encrypted `goodbase_webhooks` inbound
endpoint vault (see below).

### Minimum restricted key (`rk_`) permissions

| Stripe resource | Access | Used for |
| --- | --- | --- |
| Customers | Write | Lazy customer creation and refetching customer events |
| Checkout Sessions | Write | Creating hosted subscription/one-time sessions and return sync |
| Customer Portal | Write | Creating `flow_data` portal sessions |
| Subscriptions & Subscription Items | Write | Syncing subscriptions and updating `:auto` seat quantities |
| Invoices | Write | Syncing invoice history and retrying open invoices on card update |
| Prices | Read | Boot-time `PriceCache` refresh (`currency_options`, `tax_behavior`) |
| Payment Intents, Charges, Refunds, Disputes | Read | Syncing one-time orders, receipts, refunds, and disputes |
| Events (Core v2) | Read | Fetching full meter error events and nightly 48h reconciliation |
| Billing Meter Events | Write | Reporting hourly and pre-invoice `GoodBase.Usage` deltas (if using metered plans) |

## Stripe Dashboard setup

### 1. Prices and multi-currency

Create one Stripe Price per lookup key in `config/user_app.exs`:

- Give every Price the same base `default_currency` (for example `usd`) and set
  explicit `currency_options` for every other currency listed in `:currencies`.
- When `checkout: [automatic_tax: true]` is enabled, set `tax_behavior`
  (`inclusive` or `exclusive`) on both the root price and every currency option.
  `PriceCache.refresh/1` logs warnings for any missing `tax_behavior`.
- Optionally enable **Adaptive Pricing** in Stripe to localize beyond your
  explicit `currencies` list; manual `currency_options` override Adaptive Pricing
  for listed currencies.

### 2. Customer Portal

Configure the default Stripe Customer Portal in the Stripe Dashboard:

- Add the active products and prices from your catalog so `subscription_update`
  deep links can switch plans.
- Enable **Payment methods**, **Billing history**, **Customer information**
  (including **Tax IDs** when `tax_id_collection: true`), and **Cancellation**
  (plus **Pause** if you link to `subscription_pause`).
- GoodBase sends `flow_data.after_completion` redirecting straight back to
  `/dashboard/accounts/:account_slug/billing`.

### 3. Stripe Tax and emails

- Configure tax registrations, product tax codes, and thresholds in the Stripe
  Dashboard (GoodBase passes `automatic_tax`, `tax_id_collection`, and
  `customer_update: [address: :auto, name: :auto]` at Checkout).
- Keep Stripe's **successful payment receipts** and **paid invoice** emails on.
- Turn **off** Stripe's **failed payment**, **trial ending**, and **subscription
  canceled** customer emails so billing viewers receive only GoodBase's
  editable notifications and Liquid templates (`payments:payment_failed`,
  `payments:trial_ending`, `payments:subscription_ended`, and
  `payments:low_credits`, editable at `/admin/templates`).

### 4. Billing Meters (metered plans only)

- Create a Stripe Billing Meter whose `event_name` **and** metered Price
  `lookup_key` both match the configured value in `plans.<plan>.prices.metered`
  (for example `exports: "exports_overage"` uses `"exports_overage"` as both the
  Price lookup key at Checkout and the `event_name` sent to
  `POST /v2/billing/meter_events`).
- Attach a graduated metered price (for example a free included tier plus
  per-unit overage) to the plan. GoodBase aligns metered checkouts without a
  trial to a UTC 1st-of-month `billing_cycle_anchor` so Stripe billing cycles
  reset with `GoodBase.Usage` UTC calendar months.
- `UsageReporter` reports committed usage (`current`, never pending `reserved`)
  hourly via `POST /v2/billing/meter_events` and flushes once more when
  `v1.invoice.created` arrives during Stripe's draft window.

### 5. Inbound webhook endpoint and Stripe v2 Event Destination

GoodBase receives **thin** v2 Core Events (`object: "v2.core.event"`) through
`apps/goodbase_webhooks`:

1. Sign in as a superadmin, open `/admin/inbound-webhooks`, and create an
   installation endpoint with handler **`stripe`**. Copy its public receiver URL
   (`https://<your-host>/webhooks/in/<token>`).
2. Create a Stripe **Event Destination** in Workbench (or via
   `POST /v2/core/event_destinations`) with:
   - `type`: `"webhook_endpoint"`
   - `event_payload`: `"thin"`
   - `events_from`: `["@self"]`
   - `include`: `["webhook_endpoint.signing_secret"]` (required to read
     `whsec_...` on creation)
   - `webhook_endpoint.url`: the GoodBase receiver URL from step 1
   - `enabled_events`:
     - **Checkout:** `v1.checkout.session.completed`,
       `v1.checkout.session.async_payment_succeeded`,
       `v1.checkout.session.async_payment_failed`
     - **Subscriptions:** `v1.customer.subscription.created`,
       `v1.customer.subscription.updated`, `v1.customer.subscription.deleted`,
       `v1.customer.subscription.paused`, `v1.customer.subscription.resumed`,
       `v1.customer.subscription.trial_will_end`
     - **Invoices:** `v1.invoice.created`, `v1.invoice.paid`,
       `v1.invoice.payment_failed`, `v1.invoice.payment_action_required`,
       `v1.invoice.finalized`
     - **Customers & payment methods:** `v1.customer.updated`,
       `v1.customer.deleted`, `v1.customer.invoice_settings_changed`,
       `v1.payment_method.attached`
     - **Metered usage:** `v1.billing.meter.error_report_triggered`,
       `v1.billing.meter.no_meter_found`
     - **Orders, refunds & disputes:** `v1.charge.refunded`,
       `v1.refund.created`, `v1.refund.succeeded`, `v1.refund.failed`,
       `v1.charge.dispute.created`, `v1.charge.dispute.closed`
     - **Health check:** `v2.core.event_destination.ping`
3. Paste the destination's `whsec_...` secret into the GoodBase inbound endpoint.
   For zero-downtime secret rotation, use the endpoint's **Rotate secret** flow
   (the verifier checks all active vault secrets in constant time).
4. Trigger a test ping (`POST /v2/core/event_destinations/:id/ping`) and confirm
   a `200` / processed entry appears under `/admin/inbound-webhooks`.

## Local development with Stripe CLI

Use Stripe CLI v1.51.0 or newer to forward thin events to your local inbound
endpoint token:

```sh
stripe listen \
  --forward-thin-to http://localhost:4000/webhooks/in/<endpoint-token> \
  --thin-events "*"
```

Paste the CLI's printed `whsec_...` into the local `stripe` endpoint in
`/admin/inbound-webhooks`.

Useful sandbox checks:

- **Multi-currency localization:** Check out with Stripe's `+location_XX` email
  suffixes (for example `buyer+location_FR@example.com` or
  `buyer+location_JP@example.com`) to verify `currency_options` and zero-decimal
  formatting.
- **Meter validation errors:** Run
  `stripe trigger v1.billing.meter.error_report_triggered` and inspect the
  captured `[:goodbase_payments, :meter, :error]` entry in `/admin/debug-log`.
- **Replay safety:** Replay any processed event from `/admin/inbound-webhooks`
  and verify `payments_*` rows, `account_profile_assignments.revision`, and
  `payments_credit_balances` do not double-apply.

## Using Payments from your product app

### Subscription access and gating

Read local mirrored state (never call Stripe on request paths):

```elixir
# Boolean paid-plan access (respects past_due_grace_days)
GoodBase.Payments.access?(account_id)

# Effective plan key (paid plan when active, else configured :free_plan)
GoodBase.Payments.plan_key(account_id)

# Check :active, {:plan, "team"}, or [plans: ["team", "scale"]]
GoodBase.Payments.entitled?(account_id, plans: ["team", "scale"])
```

Gate LiveViews or Plug pipelines with `GoodBase.PaymentsWeb.RequireSubscription`
(redirects unentitled accounts to `/dashboard/accounts/:account_slug/billing`):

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

- `billing:view` defaults to **Owner** and **Admin** (can view billing, invoices,
  orders, credits, and top-bar dunning alerts).
- `billing:manage` defaults to **Owner** only (required for Checkout, Customer
  Portal, and one-time purchases).
- User-initiated billing session writes (`Checkout.create_session/3`,
  `Checkout.complete_return/3`, `Portal.create_session/3`, and
  `Orders.create_checkout_session/3`) verify `billing:manage` and refuse
  impersonated scopes; Stripe HTTP calls run outside database transactions so
  row locks are never held across network I/O.
- Programmatic `GoodBase.Payments.Credits` functions accept an `account_id` (and
  optional `:actor` for audit logs) without user-scope checks; enforce
  permissions at the boundary before exposing credit mutations to end users.
- Superadmin actions in `Admin.AccountBillingComponent` (`resync` and
  `adjust_credits`) re-verify live superadmin status in Postgres via
  `GoodBase.FeatureFlags.authorize_superadmin/1` and refuse impersonation.

## Operations, jobs, and observability

### PgFlow jobs

| Queue | Schedule | Purpose |
| --- | --- | --- |
| `:payments_reconcile` | `15 4 * * *` (nightly) | Polls `GET /v2/core/events` over a 48-hour window (chunked at 20 types) and feeds unseen events into `WebhookHandler`. |
| `:payments_usage_report` | `0 * * * *` (hourly) | Reports committed `GoodBase.Usage` deltas to `POST /v2/billing/meter_events` under per-account advisory locks. |
| `:payments_seat_sync` | Event-driven | Syncs `:auto` seat counts to Stripe after `accounts.member.{invited,removed,locked,unlocked}`. |

### Superadmin recovery tools

- **Manual Stripe resync:** Open `/admin/accounts/:id?section=billing` and click
  **Resync from Stripe** to run `GoodBase.Payments.Sync.resync_account/2`.
- **Manual credit adjustments:** Use the **Adjust credits** form on
  `/admin/accounts/:id?section=billing` (audited under the superadmin actor;
  refuses impersonation).
- **Comped plans:** Grant temporary plan overrides in `/admin/account-profiles`
  with an expiry date rather than creating zero-dollar Stripe subscriptions.
- **Webhook failures:** Permanent webhook errors (`:livemode_mismatch`,
  `:unknown_customer`, `:missing_product_key`) surface on
  `/admin/inbound-webhooks` for inspection and manual replay.

### Telemetry and DebugLog

`GoodBase.Payments.Application` registers these events with `GoodBase.DebugLog`
(redacting keys, secrets, and tokenized URLs) and `GoodBaseWeb.Telemetry`:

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
