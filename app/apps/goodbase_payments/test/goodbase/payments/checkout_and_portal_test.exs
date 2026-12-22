defmodule GoodBase.Payments.CheckoutAndPortalTest do
  use GoodBase.PaymentsWeb.ConnCase, async: false

  import GoodBase.AccountsFixtures

  alias GoodBase.AccountProfiles.{Command, Store}
  alias GoodBase.{AccountProfilesFixtures, Accounts, Authorization, Repo, TestEnv}
  alias GoodBase.Accounts.Scope
  alias GoodBase.Payments
  alias GoodBase.Payments.{Checkout, Customer, Portal, PriceCache, Subscription, SubscriptionItem}
  alias Plug.Conn.Query

  @catalog_config [
    free_plan: "free",
    default_currency: "usd",
    currencies: ["usd", "eur", "jpy"],
    plans: [
      free: [profile: "standard"],
      team: [
        profile: "pro",
        prices: [base: "team_monthly", seat: "team_seat_monthly"],
        annual: [base: "team_yearly", seat: "team_seat_yearly"],
        seats: :auto,
        trial_days: 14
      ]
    ],
    checkout: [automatic_tax: false, tax_id_collection: false, allow_promotion_codes: true],
    past_due_grace_days: 7
  ]

  setup do
    enable_payments_web_hooks()
    TestEnv.put_env_on_exit(:goodbase_payments, GoodBase.Payments, @catalog_config)
    _ctx = AccountProfilesFixtures.install!()

    {:ok, _pro} =
      Store.change(%Command{
        action: "create",
        key: "pro",
        label: "Pro",
        values: %{}
      })

    PriceCache.clear()

    PriceCache.put_prices([
      %{
        "id" => "price_team_base",
        "lookup_key" => "team_monthly",
        "currency" => "usd",
        "unit_amount" => 2900,
        "currency_options" => %{
          "eur" => %{"unit_amount" => 2700},
          "jpy" => %{"unit_amount" => 4500}
        }
      },
      %{
        "id" => "price_team_seat",
        "lookup_key" => "team_seat_monthly",
        "currency" => "usd",
        "unit_amount" => 1000
      }
    ])

    on_exit(&PriceCache.clear/0)

    owner = user_fixture()
    {:ok, account} = Accounts.create_account_with_owner(%{name: "Acme"}, owner)
    {:ok, owner_scope} = Authorization.load_scope(Scope.for_user(owner), account)

    admin = user_fixture()
    account_user_fixture(admin, account, :admin)
    {:ok, admin_scope} = Authorization.load_scope(Scope.for_user(admin), account)

    %{
      owner: owner,
      account: account,
      owner_scope: owner_scope,
      admin: admin,
      admin_scope: admin_scope
    }
  end

  describe "Checkout.create_session/3" do
    test "creates customer lazily and starts hosted Checkout with explicit currency and trial",
         ctx do
      Req.Test.expect(GoodBase.Payments.Stripe, 2, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        decoded = Query.decode(body)

        case conn.request_path do
          "/v1/customers" ->
            assert decoded["metadata"]["account_id"] == ctx.account.id

            Req.Test.json(conn, %{
              "id" => "cus_chk_1",
              "livemode" => false,
              "email" => ctx.owner.email
            })

          "/v1/checkout/sessions" ->
            assert decoded["ui_mode"] == "hosted"
            assert decoded["mode"] == "subscription"
            assert decoded["customer"] == "cus_chk_1"
            assert decoded["client_reference_id"] == ctx.account.id
            assert decoded["currency"] == "eur"
            assert decoded["allow_promotion_codes"] == "true"
            assert decoded["subscription_data"]["trial_period_days"] == "14"

            assert decoded["line_items"]["0"] == %{
                     "price" => "price_team_base",
                     "quantity" => "1"
                   }

            assert decoded["line_items"]["1"] == %{
                     "price" => "price_team_seat",
                     "quantity" => "3"
                   }

            assert [key] = Plug.Conn.get_req_header(conn, "idempotency-key")
            assert key =~ "checkout:#{ctx.account.id}:team:monthly:eur:"

            Req.Test.json(conn, %{
              "id" => "cs_test_1",
              "url" => "https://checkout.stripe.com/c/pay/cs_test_1"
            })
        end
      end)

      assert {:ok, %{id: "cs_test_1", url: "https://checkout.stripe.com/c/pay/cs_test_1"}} =
               Checkout.create_session(ctx.owner_scope, :team, currency: "eur", seat_quantity: 3)

      assert Payments.customer_for_account(ctx.account.id).provider_customer_id == "cus_chk_1"
    end

    test "omits currency when nil for automatic localization", ctx do
      %Customer{}
      |> Customer.changeset(%{
        account_id: ctx.account.id,
        provider_customer_id: "cus_auto_1",
        livemode: false
      })
      |> Repo.insert!()

      Req.Test.expect(GoodBase.Payments.Stripe, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        decoded = Query.decode(body)
        refute Map.has_key?(decoded, "currency")

        Req.Test.json(conn, %{
          "id" => "cs_auto_1",
          "url" => "https://checkout.stripe.com/c/pay/cs_auto_1"
        })
      end)

      assert {:ok, %{id: "cs_auto_1"}} = Checkout.create_session(ctx.owner_scope, :team)
    end

    test "refuses non-managers, impersonation, and duplicate live subscriptions", ctx do
      assert {:error, :unauthorized} = Checkout.create_session(ctx.admin_scope, :team)

      impersonated = %{ctx.owner_scope | impersonator: %{user: user_fixture()}}
      assert {:error, :unauthorized} = Checkout.create_session(impersonated, :team)

      customer =
        %Customer{}
        |> Customer.changeset(%{
          account_id: ctx.account.id,
          provider_customer_id: "cus_dup_1",
          livemode: false
        })
        |> Repo.insert!()

      %Subscription{}
      |> Subscription.changeset(%{
        account_id: ctx.account.id,
        customer_id: customer.id,
        provider_subscription_id: "sub_dup_1",
        livemode: false,
        plan_key: "team",
        status: :active,
        provider_status: "active"
      })
      |> Repo.insert!()

      assert {:error, :active_subscription_exists} =
               Checkout.create_session(ctx.owner_scope, :team)
    end
  end

  describe "Portal.create_session/3" do
    test "builds flow_data deep links and guards subscription_update_confirm to single-item subscriptions",
         ctx do
      customer =
        %Customer{}
        |> Customer.changeset(%{
          account_id: ctx.account.id,
          provider_customer_id: "cus_portal_1",
          livemode: false
        })
        |> Repo.insert!()

      sub =
        %Subscription{}
        |> Subscription.changeset(%{
          account_id: ctx.account.id,
          customer_id: customer.id,
          provider_subscription_id: "sub_portal_1",
          livemode: false,
          plan_key: "team",
          status: :active,
          provider_status: "active"
        })
        |> Repo.insert!()

      %SubscriptionItem{}
      |> SubscriptionItem.changeset(%{
        subscription_id: sub.id,
        provider_item_id: "si_single_1",
        provider_price_id: "price_team_base",
        role: :base,
        quantity: 1
      })
      |> Repo.insert!()

      Req.Test.expect(GoodBase.Payments.Stripe, 2, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        decoded = Query.decode(body)

        case decoded["flow_data"]["type"] do
          "payment_method_update" ->
            assert decoded["flow_data"]["after_completion"]["type"] == "redirect"

            assert decoded["flow_data"]["after_completion"]["redirect"]["return_url"] =~
                     "/dashboard/accounts/#{ctx.account.slug}/billing"

            Req.Test.json(conn, %{
              "id" => "bps_pm_1",
              "url" => "https://billing.stripe.com/p/pm_1"
            })

          "subscription_update_confirm" ->
            assert decoded["flow_data"]["subscription_update_confirm"]["subscription"] ==
                     "sub_portal_1"

            assert decoded["flow_data"]["subscription_update_confirm"]["items"]["0"] == %{
                     "id" => "si_single_1",
                     "price" => "price_new",
                     "quantity" => "1"
                   }

            Req.Test.json(conn, %{
              "id" => "bps_confirm_1",
              "url" => "https://billing.stripe.com/p/confirm_1"
            })
        end
      end)

      assert {:ok, %{id: "bps_pm_1"}} =
               Portal.create_session(ctx.owner_scope, :payment_method_update)

      assert {:ok, %{id: "bps_confirm_1"}} =
               Portal.create_session(ctx.owner_scope, :subscription_update_confirm,
                 price_id: "price_new"
               )

      # Adding a second item makes subscription_update_confirm fail with :multi_item_subscription.
      %SubscriptionItem{}
      |> SubscriptionItem.changeset(%{
        subscription_id: sub.id,
        provider_item_id: "si_seat_2",
        provider_price_id: "price_team_seat",
        role: :seat,
        quantity: 2
      })
      |> Repo.insert!()

      assert {:error, :multi_item_subscription} =
               Portal.create_session(ctx.owner_scope, :subscription_update_confirm,
                 price_id: "price_new"
               )

      assert {:error, :unauthorized} = Portal.create_session(ctx.admin_scope, :home)

      impersonated = %{ctx.owner_scope | impersonator: %{user: user_fixture()}}
      assert {:error, :unauthorized} = Portal.create_session(impersonated, :home)
    end
  end

  describe "CheckoutReturnController" do
    test "syncs completed checkout session on return and redirects to billing", ctx do
      Req.Test.expect(GoodBase.Payments.Stripe, fn conn ->
        assert conn.request_path == "/v1/checkout/sessions/cs_return_1"

        Req.Test.json(conn, %{
          "id" => "cs_return_1",
          "client_reference_id" => ctx.account.id,
          "customer" => %{
            "id" => "cus_ret_1",
            "livemode" => false,
            "email" => ctx.owner.email,
            "currency" => "usd",
            "metadata" => %{"account_id" => ctx.account.id}
          },
          "subscription" => %{
            "id" => "sub_ret_1",
            "customer" => "cus_ret_1",
            "livemode" => false,
            "status" => "active",
            "currency" => "usd",
            "cancel_at_period_end" => false,
            "items" => %{
              "data" => [
                %{
                  "id" => "si_ret_1",
                  "quantity" => 1,
                  "price" => %{"id" => "price_team_base", "lookup_key" => "team_monthly"}
                }
              ]
            }
          }
        })
      end)

      conn =
        ctx.conn
        |> log_in_user(ctx.owner)
        |> get("/dashboard/accounts/#{ctx.account.slug}/billing/return?session_id=cs_return_1")

      assert redirected_to(conn) == "/dashboard/accounts/#{ctx.account.slug}/billing"
      assert Payments.live_subscription(ctx.account.id).provider_subscription_id == "sub_ret_1"
    end
  end
end
