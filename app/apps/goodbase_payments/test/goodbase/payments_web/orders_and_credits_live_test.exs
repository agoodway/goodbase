defmodule GoodBase.PaymentsWeb.OrdersAndCreditsLiveTest do
  use GoodBase.PaymentsWeb.ConnCase, async: false

  import GoodBase.AccountsFixtures
  import Phoenix.LiveViewTest

  alias GoodBase.{Accounts, Repo, TestEnv}
  alias GoodBase.Payments.{Credits, Customer, Order, PriceCache}

  @catalog_config [
    free_plan: "free",
    default_currency: "usd",
    currencies: ["usd", "eur", "jpy"],
    plans: [
      free: [profile: "standard"]
    ],
    products: [
      credits_500: [
        name: "Starter Pack",
        price: "credits_500_once",
        credits: 500,
        bonus_credits: 50
      ],
      onboarding: [
        name: "Onboarding",
        price: "onboarding_once"
      ]
    ],
    credits: [low_balance_threshold: 100]
  ]

  setup do
    enable_payments_web_hooks()
    TestEnv.put_env_on_exit(:goodbase_payments, GoodBase.Payments, @catalog_config)
    PriceCache.clear()

    PriceCache.put_prices([
      %{
        "id" => "price_pack_500",
        "lookup_key" => "credits_500_once",
        "currency" => "usd",
        "unit_amount" => 1500,
        "currency_options" => %{
          "eur" => %{"unit_amount" => 1400},
          "jpy" => %{"unit_amount" => 2200}
        }
      },
      %{
        "id" => "price_onboarding",
        "lookup_key" => "onboarding_once",
        "currency" => "usd",
        "unit_amount" => 9900,
        "currency_options" => %{
          "eur" => %{"unit_amount" => 9000},
          "jpy" => %{"unit_amount" => 14_500}
        }
      }
    ])

    :ok
  end

  test "BillingLive renders prepaid credits, low-balance warning, packs, orders, and currency switch",
       %{conn: conn} do
    owner = user_fixture()
    {:ok, account} = Accounts.create_account_with_owner(%{name: "Credit Lab"}, owner)

    customer =
      %Customer{}
      |> Customer.changeset(%{
        account_id: account.id,
        provider_customer_id: "cus_live_order_1",
        livemode: false
      })
      |> Repo.insert!()

    %Order{}
    |> Order.changeset(%{
      account_id: account.id,
      customer_id: customer.id,
      provider_checkout_session_id: "cs_live_order_1",
      livemode: false,
      product_key: "onboarding",
      status: :paid,
      currency: "usd",
      amount_total: 9900,
      receipt_url: "https://pay.stripe.com/receipts/live_1",
      paid_at: ~U[2026-12-20 12:00:00Z]
    })
    |> Repo.insert!()

    assert {:ok, _} = Credits.grant(account.id, 150, "g:live", description: "Initial pack")
    assert {:ok, _} = Credits.consume(account.id, 90, "c:live", description: "API batch")

    conn = log_in_user(conn, owner)
    {:ok, lv, html} = live(conn, ~p"/dashboard/accounts/#{account.slug}/billing")

    assert html =~ "Prepaid credits"
    assert html =~ "Low credit balance"
    assert html =~ "Starter Pack"
    assert html =~ "+50 bonus"
    assert html =~ "$15.00"
    assert html =~ "550 credits total"
    assert html =~ "API batch"
    assert html =~ "One-time purchases"
    assert html =~ "$99.00"
    assert html =~ "Receipt"
    assert has_element?(lv, "#billing-buy-credits_500")
    assert has_element?(lv, "#billing-buy-onboarding")

    # Switching to JPY formats zero-decimal amounts for packs and one-time products.
    jpy_html = lv |> element("#billing-credits-currency-jpy-btn") |> render_click()
    assert jpy_html =~ "¥2,200"
    assert jpy_html =~ "¥14,500"
  end

  test "BillingLive hides buy buttons for Admin (billing:view only) and hides sections when unused",
       %{conn: conn} do
    owner = user_fixture()
    {:ok, account} = Accounts.create_account_with_owner(%{name: "Admin View Co"}, owner)
    admin = user_fixture()
    account_user_fixture(admin, account, :admin)

    conn = log_in_user(conn, admin)
    {:ok, lv, html} = live(conn, ~p"/dashboard/accounts/#{account.slug}/billing")

    assert html =~ "Starter Pack"
    refute has_element?(lv, "#billing-buy-credits_500")
    assert html =~ "Owner permission required"

    # When no products, credits, or orders exist, both panels stay hidden.
    TestEnv.put_env_on_exit(:goodbase_payments, GoodBase.Payments,
      free_plan: "free",
      default_currency: "usd",
      currencies: ["usd"],
      plans: [free: [profile: "standard"]]
    )

    {:ok, lv2, _html2} = live(conn, ~p"/dashboard/accounts/#{account.slug}/billing")
    refute has_element?(lv2, "#billing-credits")
    refute has_element?(lv2, "#billing-orders")
  end

  test "Admin AccountBillingComponent shows credit balance and lets superadmin adjust credits",
       %{conn: conn} do
    superadmin = user_fixture() |> Ecto.Changeset.change(superadmin: true) |> Repo.update!()
    {:ok, account} = Accounts.create_account_with_owner(%{name: "Admin Credit Org"}, superadmin)

    conn = log_in_user(conn, superadmin)
    {:ok, lv, html} = live(conn, ~p"/admin/accounts/#{account.id}?section=billing")

    assert html =~ "Credit balance"
    assert html =~ "Adjust credits"
    assert has_element?(lv, "#admin-credit-adjust-form")

    lv
    |> form("#admin-credit-adjust-form",
      credit_adjustment: %{delta: "250", reason: "Enterprise onboarding bonus"}
    )
    |> render_submit()

    assert Credits.balance(account.id) == 250
    assert render(lv) =~ "Adjusted credits by 250. New balance: 250."
    assert element(lv, "#admin-billing-credit-balance") |> render() =~ "250"

    # Demoting superadmin in DB blocks subsequent adjust_credits on the open LiveView.
    {:ok, _demoted} = Accounts.set_superadmin(superadmin, false)

    lv
    |> form("#admin-credit-adjust-form",
      credit_adjustment: %{delta: "500", reason: "Unauthorized after demotion"}
    )
    |> render_submit()

    assert Credits.balance(account.id) == 250
    assert render(lv) =~ "Superadmin access required"
  end

  test "BillingLive buy_product redirects to Stripe Checkout and impersonation suppresses billing actions",
       %{conn: conn} do
    owner = user_fixture()
    {:ok, account} = Accounts.create_account_with_owner(%{name: "Buy & Imp Co"}, owner)
    other_owner = user_fixture()
    account_user_fixture(other_owner, account, :owner)

    # Owner clicking buy_product redirects to Stripe Checkout URL.
    Req.Test.stub(GoodBase.Payments.Stripe, fn req_conn ->
      case req_conn.request_path do
        "/v1/customers" ->
          Req.Test.json(req_conn, %{"id" => "cus_buy_lv_1", "livemode" => false})

        "/v1/checkout/sessions" ->
          Req.Test.json(req_conn, %{
            "id" => "cs_buy_lv_1",
            "url" => "https://checkout.stripe.com/c/buy_lv_1"
          })
      end
    end)

    {:ok, lv, _html} =
      conn
      |> log_in_user(owner)
      |> live(~p"/dashboard/accounts/#{account.slug}/billing")

    assert {:error, {:redirect, %{to: "https://checkout.stripe.com/c/buy_lv_1"}}} =
             lv |> element("#billing-buy-credits_500") |> render_click()

    # Impersonated owner sees #billing-impersonation-notice and no buy/manage buttons.
    imp_conn =
      build_conn()
      |> log_in_user(other_owner)
      |> post("/dashboard/accounts/#{account.slug}/impersonation", %{"user_id" => owner.id})
      |> recycle()

    {:ok, imp_lv, imp_html} = live(imp_conn, ~p"/dashboard/accounts/#{account.slug}/billing")
    assert has_element?(imp_lv, "#billing-impersonation-notice")
    refute has_element?(imp_lv, "#billing-buy-credits_500")
    assert imp_html =~ "Billing actions are disabled while impersonating"
  end
end
