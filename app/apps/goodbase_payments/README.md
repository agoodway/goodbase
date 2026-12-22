# GoodBase Payments

Opt-in billing app for GoodBase accounts, backed by Stripe hosted Checkout,
Stripe Customer Portal (`flow_data` deep links), multi-currency Prices
(`currency_options` and Adaptive Pricing), and Stripe v2 thin events delivered
through `apps/goodbase_webhooks`.

## Enabling

Add `:goodbase_payments` to `app/user_apps.exs`:

```elixir
[include: [:goodbase_payments]]
```

Then run migrations from `app/`:

```sh
mix goodbase.migrate
```

## Configuration

Define plans in `app/config/user_app.exs` using Stripe price lookup keys:

```elixir
config :goodbase_payments, GoodBase.Payments,
  free_plan: "free",
  default_currency: "usd",
  currencies: ["usd", "eur", "gbp"],
  plans: [
    free: [profile: "free"],
    team: [
      profile: "team",
      prices: [base: "team_monthly", seat: "team_seat_monthly"],
      annual: [base: "team_yearly", seat: "team_seat_yearly"],
      seats: :auto,
      proration_behavior: "create_prorations",
      trial_days: 14
    ],
    enterprise: [profile: "enterprise", contact: "sales@example.com"]
  ],
  checkout: [
    automatic_tax: true,
    tax_id_collection: true,
    allow_promotion_codes: true
  ],
  past_due_grace_days: 7
```

Set `STRIPE_SECRET_KEY` (a restricted `rk_` key) and optionally
`STRIPE_API_VERSION` (default `"2026-12-16.endive"`) in the runtime
environment.
