defmodule GoodBase.Payments.PriceCacheTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias GoodBase.Payments.PriceCache

  @config [
    default_currency: "usd",
    currencies: ["usd", "eur", "jpy"],
    plans: [
      team: [
        profile: "team",
        prices: [base: "team_monthly", seat: "team_seat_monthly"]
      ],
      scale: [
        profile: "scale",
        prices: [base: "scale_monthly"]
      ]
    ]
  ]

  setup do
    PriceCache.clear()
    on_exit(&PriceCache.clear/0)
    :ok
  end

  test "refreshes prices with currency_options and resolves per-currency amounts" do
    Req.Test.expect(GoodBase.Payments.Stripe, fn conn ->
      Req.Test.json(conn, %{
        "data" => [
          %{
            "id" => "price_team_base",
            "lookup_key" => "team_monthly",
            "currency" => "usd",
            "unit_amount" => 2900,
            "tax_behavior" => "exclusive",
            "recurring" => %{"interval" => "month", "interval_count" => 1},
            "currency_options" => %{
              "usd" => %{"unit_amount" => 2900, "tax_behavior" => "exclusive"},
              "eur" => %{"unit_amount" => 2700, "tax_behavior" => "inclusive"},
              "jpy" => %{"unit_amount" => 4500, "tax_behavior" => "exclusive"}
            }
          },
          %{
            "id" => "price_team_seat",
            "lookup_key" => "team_seat_monthly",
            "currency" => "usd",
            "unit_amount" => 1000,
            "tax_behavior" => "exclusive",
            "recurring" => %{"interval" => "month", "interval_count" => 1}
          }
        ]
      })
    end)

    log =
      capture_log(fn ->
        assert {:ok, %{loaded: 2, missing: ["scale_monthly"]}} =
                 PriceCache.refresh(config: @config)
      end)

    assert log =~ "scale_monthly"

    assert {:ok, price} = PriceCache.fetch("team_monthly")
    assert price.id == "price_team_base"
    assert {:ok, ^price} = PriceCache.fetch_by_id("price_team_base")

    assert {:ok, %{currency: "eur", unit_amount: 2700, tax_behavior: "inclusive"}} =
             PriceCache.price_for_currency("team_monthly", "EUR")

    assert {:ok, %{currency: "jpy", unit_amount: 4500, tax_behavior: "exclusive"}} =
             PriceCache.price_for_currency("team_monthly", :jpy)

    assert {:ok, %{currency: "usd", unit_amount: 1000}} =
             PriceCache.price_for_currency("team_seat_monthly", "usd")

    assert :error = PriceCache.price_for_currency("team_seat_monthly", "gbp")

    assert PriceCache.plan_checkout_ready?(:team, :monthly, @config)
    refute PriceCache.plan_checkout_ready?(:scale, :monthly, @config)
  end

  test "returns {:error, reason} without crashing when provider fails" do
    Req.Test.expect(GoodBase.Payments.Stripe, fn conn ->
      conn
      |> Plug.Conn.put_status(503)
      |> Req.Test.json(%{"error" => %{"message" => "unavailable"}})
    end)

    capture_log(fn ->
      assert {:error, %{status: 503, transient?: true}} = PriceCache.refresh(config: @config)
    end)

    refute PriceCache.plan_checkout_ready?(:team, :monthly, @config)
  end
end
