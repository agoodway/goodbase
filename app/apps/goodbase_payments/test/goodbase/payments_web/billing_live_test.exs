defmodule GoodBase.PaymentsWeb.BillingLiveTest do
  use GoodBase.PaymentsWeb.ConnCase, async: false

  import GoodBase.AccountsFixtures

  alias GoodBase.{Accounts, Repo, TestEnv}
  alias GoodBase.Payments.{Customer, Invoice, PriceCache, Subscription, SubscriptionItem}

  @catalog_config [
    free_plan: "free",
    default_currency: "usd",
    currencies: ["usd", "eur", "jpy"],
    plans: [
      free: [profile: "standard"],
      team: [
        profile: "pro",
        prices: [base: "team_monthly", seat: "team_seat_monthly"],
        annual: [base: "team_yearly"],
        trial_days: 14
      ],
      enterprise: [profile: "enterprise", contact: "sales@example.com"]
    ],
    past_due_grace_days: 7
  ]

  setup do
    enable_payments_web_hooks()
    TestEnv.put_env_on_exit(:goodbase_payments, GoodBase.Payments, @catalog_config)
    PriceCache.clear()

    PriceCache.put_prices([
      %{
        "id" => "price_team_m",
        "lookup_key" => "team_monthly",
        "currency" => "usd",
        "unit_amount" => 2900,
        "currency_options" => %{
          "eur" => %{"unit_amount" => 2700},
          "jpy" => %{"unit_amount" => 4500}
        }
      },
      %{
        "id" => "price_team_seat_m",
        "lookup_key" => "team_seat_monthly",
        "currency" => "usd",
        "unit_amount" => 1000,
        "currency_options" => %{
          "eur" => %{"unit_amount" => 900},
          "jpy" => %{"unit_amount" => 1500}
        }
      },
      %{
        "id" => "price_team_y",
        "lookup_key" => "team_yearly",
        "currency" => "usd",
        "unit_amount" => 29_000,
        "currency_options" => %{
          "eur" => %{"unit_amount" => 27_000},
          "jpy" => %{"unit_amount" => 45_000}
        }
      }
    ])

    on_exit(&PriceCache.clear/0)

    owner = user_fixture()
    {:ok, account} = Accounts.create_account_with_owner(%{name: "Billing Co"}, owner)
    admin = user_fixture()
    member = user_fixture()
    account_user_fixture(admin, account, :admin)
    account_user_fixture(member, account, :member)

    %{owner: owner, admin: admin, member: member, account: account}
  end

  test "redirects members without billing:view and hides management actions for admins", ctx do
    path = "/dashboard/accounts/#{ctx.account.slug}/billing"

    assert {:error, {:redirect, %{to: redirect_to}}} =
             ctx.conn |> log_in_user(ctx.member) |> live(path)

    assert redirect_to == "/dashboard/accounts/#{ctx.account.slug}"

    {:ok, view, _html} = ctx.conn |> log_in_user(ctx.admin) |> live(path)
    assert has_element?(view, "#billing-summary")
    assert has_element?(view, "#billing-plans")
    assert has_element?(view, "#billing-contact-enterprise")
    refute has_element?(view, "#billing-choose-team")
  end

  test "switches currencies (2-decimal and 0-decimal) and starts hosted checkout for owners",
       ctx do
    path = "/dashboard/accounts/#{ctx.account.slug}/billing"
    {:ok, view, _html} = ctx.conn |> log_in_user(ctx.owner) |> live(path)

    assert has_element?(view, "#billing-plan-price-team", "$29.00")

    view |> element("#billing-currency-eur-btn") |> render_click()
    assert has_element?(view, "#billing-plan-price-team", "€27.00")

    view |> element("#billing-currency-jpy-btn") |> render_click()
    assert has_element?(view, "#billing-plan-price-team", "¥4,500")

    view |> element("#billing-interval-annual-btn") |> render_click()
    assert has_element?(view, "#billing-plan-price-team", "¥45,000")

    Req.Test.expect(GoodBase.Payments.Stripe, 2, fn conn ->
      case conn.request_path do
        "/v1/customers" ->
          Req.Test.json(conn, %{"id" => "cus_lv_1", "livemode" => false})

        "/v1/checkout/sessions" ->
          Req.Test.json(conn, %{
            "id" => "cs_lv_1",
            "url" => "https://checkout.stripe.com/c/pay/cs_lv_1"
          })
      end
    end)

    assert {:error, {:redirect, %{to: "https://checkout.stripe.com/c/pay/cs_lv_1"}}} =
             view |> element("#billing-choose-team") |> render_click()
  end

  test "renders past_due notice, invoice history, and Portal flow_data buttons for active subscribers",
       ctx do
    customer =
      %Customer{}
      |> Customer.changeset(%{
        account_id: ctx.account.id,
        provider_customer_id: "cus_pd_1",
        livemode: false,
        currency: "usd"
      })
      |> Repo.insert!()

    sub =
      %Subscription{}
      |> Subscription.changeset(%{
        account_id: ctx.account.id,
        customer_id: customer.id,
        provider_subscription_id: "sub_pd_1",
        livemode: false,
        plan_key: "team",
        status: :past_due,
        provider_status: "past_due",
        currency: "usd",
        past_due_since: DateTime.utc_now()
      })
      |> Repo.insert!()

    %Invoice{}
    |> Invoice.changeset(%{
      account_id: ctx.account.id,
      customer_id: customer.id,
      subscription_id: sub.id,
      provider_invoice_id: "in_pd_1",
      livemode: false,
      status: "open",
      currency: "usd",
      amount_due: 2900,
      hosted_invoice_url: "https://invoice.stripe.com/i/open_1"
    })
    |> Repo.insert!()

    path = "/dashboard/accounts/#{ctx.account.slug}/billing"
    {:ok, view, _html} = ctx.conn |> log_in_user(ctx.owner) |> live(path)

    assert has_element?(view, "#billing-past-due-notice")
    assert has_element?(view, "#billing-pay-invoice-link")
    assert has_element?(view, "#billing-portal-actions")
    assert has_element?(view, "#billing-invoices-table", "$29.00")
    refute has_element?(view, "#billing-plans")

    Req.Test.expect(GoodBase.Payments.Stripe, fn conn ->
      assert conn.request_path == "/v1/billing_portal/sessions"
      Req.Test.json(conn, %{"id" => "bps_lv_1", "url" => "https://billing.stripe.com/p/lv_1"})
    end)

    assert {:error, {:redirect, %{to: "https://billing.stripe.com/p/lv_1"}}} =
             view |> element("#billing-portal-payment-method-btn") |> render_click()
  end

  test "renders admin account billing section and resyncs from Stripe", ctx do
    superadmin = superadmin_fixture()

    customer =
      %Customer{}
      |> Customer.changeset(%{
        account_id: ctx.account.id,
        provider_customer_id: "cus_adm_1",
        livemode: false,
        currency: "usd"
      })
      |> Repo.insert!()

    {:ok, view, _html} =
      ctx.conn
      |> log_in_user(superadmin)
      |> live("/admin/accounts/#{ctx.account.id}?section=billing")

    assert has_element?(view, "#admin-account-billing", customer.provider_customer_id)

    Req.Test.expect(GoodBase.Payments.Stripe, 3, fn conn ->
      case conn.request_path do
        "/v1/customers/cus_adm_1" ->
          Req.Test.json(conn, %{
            "id" => "cus_adm_1",
            "livemode" => false,
            "currency" => "eur",
            "metadata" => %{"account_id" => ctx.account.id}
          })

        "/v1/subscriptions" ->
          Req.Test.json(conn, %{"data" => []})

        "/v1/invoices" ->
          Req.Test.json(conn, %{"data" => []})
      end
    end)

    view |> element("#admin-billing-resync-btn") |> render_click()
    assert has_element?(view, "#admin-account-billing", "EUR")

    # Handles permanent resync errors without crashing the LiveComponent.
    Req.Test.stub(GoodBase.Payments.Stripe, fn conn ->
      case conn.request_path do
        "/v1/customers/cus_adm_1" ->
          Req.Test.json(conn, %{
            "id" => "cus_adm_1",
            "livemode" => false,
            "metadata" => %{"account_id" => ctx.account.id}
          })

        "/v1/subscriptions" ->
          Req.Test.json(conn, %{
            "data" => [
              %{
                "id" => "sub_missing_prof_adm",
                "customer" => "cus_adm_1",
                "livemode" => false,
                "status" => "active",
                "currency" => "usd",
                "items" => %{
                  "data" => [
                    %{
                      "id" => "si_bad",
                      "price" => %{"id" => "price_team_m", "lookup_key" => "team_monthly"},
                      "quantity" => 1
                    }
                  ]
                }
              }
            ]
          })

        "/v1/invoices" ->
          Req.Test.json(conn, %{"data" => []})
      end
    end)

    ExUnit.CaptureLog.capture_log(fn ->
      view |> element("#admin-billing-resync-btn") |> render_click()
      assert render(view) =~ "configuration error"
    end)

    # Demoting the superadmin in Postgres blocks subsequent resync events on an open LiveView.
    {:ok, _demoted} = Accounts.set_superadmin(superadmin, false)
    view |> element("#admin-billing-resync-btn") |> render_click()
    assert render(view) =~ "Superadmin access required"
  end

  test "hides Switch plan for metered subs and includes toggle/link/loading accessibility attributes",
       ctx do
    # Unsubscribed view checks role="group", aria-pressed, and phx-disable-with
    {:ok, pick_view, pick_html} =
      ctx.conn
      |> log_in_user(ctx.owner)
      |> live("/dashboard/accounts/#{ctx.account.slug}/billing")

    assert pick_html =~ ~s(role="group")
    assert pick_html =~ ~s(aria-label="Billing interval")
    assert pick_html =~ ~s(aria-label="Currency")
    assert pick_html =~ ~s(aria-pressed="true")
    assert pick_html =~ ~s(phx-disable-with="Redirecting…")
    assert has_element?(pick_view, "#billing-interval-monthly-btn[aria-pressed='true']")

    # Active metered subscription hides Switch plan button and gives invoice links contextual aria-labels
    customer =
      %Customer{}
      |> Customer.changeset(%{
        account_id: ctx.account.id,
        provider_customer_id: "cus_metered_ui",
        livemode: false,
        currency: "usd"
      })
      |> Repo.insert!()

    sub =
      %Subscription{}
      |> Subscription.changeset(%{
        account_id: ctx.account.id,
        customer_id: customer.id,
        provider_subscription_id: "sub_metered_ui",
        livemode: false,
        plan_key: "team",
        status: :active,
        provider_status: "active",
        currency: "usd"
      })
      |> Repo.insert!()

    %SubscriptionItem{}
    |> SubscriptionItem.changeset(%{
      subscription_id: sub.id,
      provider_item_id: "si_metered_ui",
      provider_price_id: "price_metered_ui",
      role: :metered,
      quantity: 1
    })
    |> Repo.insert!()

    %Invoice{}
    |> Invoice.changeset(%{
      account_id: ctx.account.id,
      customer_id: customer.id,
      subscription_id: sub.id,
      provider_invoice_id: "in_aria_1",
      livemode: false,
      status: "paid",
      currency: "usd",
      amount_due: 2900,
      amount_paid: 2900,
      hosted_invoice_url: "https://invoice.stripe.com/i/aria_1",
      invoice_pdf: "https://invoice.stripe.com/i/aria_1/pdf"
    })
    |> Repo.insert!()

    {:ok, sub_view, sub_html} =
      ctx.conn
      |> log_in_user(ctx.owner)
      |> live("/dashboard/accounts/#{ctx.account.slug}/billing")

    refute has_element?(sub_view, "#billing-portal-switch-plan-btn")
    assert has_element?(sub_view, "#billing-portal-payment-method-btn")
    assert sub_html =~ "View invoice for"
    assert sub_html =~ "Download PDF invoice for"
  end
end
