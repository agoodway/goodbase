defmodule GoodBase.Payments.CatalogTest do
  use ExUnit.Case, async: true

  alias GoodBase.Payments.Catalog

  @sample_config [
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
      legacy_pro: [
        profile: "pro",
        prices: [base: "legacy_pro_monthly"],
        hidden: true
      ],
      scale: [
        profile: "scale",
        prices: [
          base: "scale_monthly",
          seat: "scale_seat_monthly",
          metered: [exports: "exports_overage"]
        ],
        seats: :capped
      ],
      enterprise: [profile: "enterprise", contact: "sales@example.com"]
    ],
    past_due_grace_days: 7
  ]

  test "validates config, hides grandfathered plans, and indexes lookup keys" do
    assert :ok = Catalog.validate!(@sample_config)
    assert Catalog.default_currency(@sample_config) == "usd"
    assert Catalog.currencies(@sample_config) == ["usd", "eur", "gbp"]
    assert Catalog.free_plan(@sample_config).key == "free"

    visible_keys = Enum.map(Catalog.visible_plans(@sample_config), & &1.key)
    assert visible_keys == ["free", "team", "scale", "enterprise"]

    {:ok, team} = Catalog.fetch_plan(:team, @sample_config)
    assert Catalog.plan_lookup_keys(team, :monthly) == ["team_monthly", "team_seat_monthly"]
    assert Catalog.plan_lookup_keys(team, :annual) == ["team_yearly", "team_seat_yearly"]

    index = Catalog.lookup_key_index(@sample_config)

    assert index["team_seat_yearly"] == %{
             plan_key: "team",
             interval: :annual,
             role: :seat,
             usage_key: nil
           }

    assert index["exports_overage"] == %{
             plan_key: "scale",
             interval: :monthly,
             role: :metered,
             usage_key: "exports"
           }
  end

  test "rejects invalid currencies, missing free_plan, duplicate lookup keys, and bad options" do
    assert_raise ArgumentError, ~r/default_currency/, fn ->
      Catalog.validate!(default_currency: "usd", currencies: ["eur"], plans: [])
    end

    assert_raise ArgumentError, ~r/free_plan/, fn ->
      Catalog.validate!(free_plan: "missing", plans: [team: [profile: "team"]])
    end

    assert_raise ArgumentError, ~r/duplicate Stripe lookup key/, fn ->
      Catalog.validate!(
        plans: [
          a: [profile: "a", prices: [base: "shared_key"]],
          b: [profile: "b", prices: [base: "shared_key"]]
        ]
      )
    end

    assert_raise ArgumentError, ~r/:seats/, fn ->
      Catalog.validate!(plans: [a: [profile: "a", seats: :invalid]])
    end

    assert_raise ArgumentError, ~r/:trial_days/, fn ->
      Catalog.validate!(plans: [a: [profile: "a", trial_days: 0]])
    end

    assert_raise ArgumentError, ~r/:past_due_grace_days/, fn ->
      Catalog.validate!(plans: [], past_due_grace_days: -1)
    end

    assert_raise ArgumentError, ~r/prices\.seat is missing/, fn ->
      Catalog.validate!(
        plans: [scale: [profile: "scale", prices: [base: "scale_monthly"], seats: :capped]]
      )
    end

    assert_raise ArgumentError, ~r/annual\.seat is missing/, fn ->
      Catalog.validate!(
        plans: [
          team: [
            profile: "team",
            prices: [base: "team_m", seat: "team_seat_m"],
            annual: [base: "team_y"],
            seats: :auto
          ]
        ]
      )
    end
  end
end
