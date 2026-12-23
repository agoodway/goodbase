defmodule GoodBase.Payments.OrdersTest do
  use GoodBase.DataCase, async: false

  import Ecto.Query
  import GoodBase.AccountsFixtures

  alias GoodBase.{Accounts, Authorization, Repo, TestEnv}
  alias GoodBase.Accounts.Scope

  alias GoodBase.Payments.{
    Checkout,
    Credits,
    CreditTransaction,
    Customer,
    Order,
    Orders,
    PriceCache,
    Subscription
  }

  alias GoodBase.Payments.Stripe.WebhookHandler

  @catalog_config [
    free_plan: "free",
    default_currency: "usd",
    currencies: ["usd", "eur", "jpy"],
    plans: [
      free: [profile: "standard"],
      team: [profile: "pro", prices: [base: "team_monthly"]]
    ],
    products: [
      credits_1000: [
        name: "1,000 Credits Pack",
        price: "credits_1000_once",
        credits: 1000,
        bonus_credits: 200
      ],
      onboarding: [
        name: "White-Glove Onboarding",
        price: "onboarding_once"
      ],
      legacy_pack: [
        name: "Legacy Pack",
        price: "legacy_pack_once",
        credits: 500,
        hidden: true
      ]
    ],
    checkout: [
      automatic_tax: true,
      tax_id_collection: true,
      allow_promotion_codes: true
    ],
    credits: [low_balance_threshold: 100]
  ]

  setup do
    TestEnv.put_env_on_exit(:goodbase_payments, GoodBase.Payments, @catalog_config)
    PriceCache.clear()

    PriceCache.put_prices([
      %{
        "id" => "price_credits_1000",
        "lookup_key" => "credits_1000_once",
        "currency" => "usd",
        "unit_amount" => 2000,
        "tax_behavior" => "exclusive",
        "currency_options" => %{
          "eur" => %{"unit_amount" => 1900, "tax_behavior" => "exclusive"},
          "jpy" => %{"unit_amount" => 3000, "tax_behavior" => "exclusive"}
        }
      },
      %{
        "id" => "price_onboarding",
        "lookup_key" => "onboarding_once",
        "currency" => "usd",
        "unit_amount" => 50_000,
        "tax_behavior" => "exclusive"
      }
    ])

    owner = user_fixture()
    {:ok, account} = Accounts.create_account_with_owner(%{name: "Order Corp"}, owner)
    {:ok, scope} = Authorization.load_scope(Scope.for_user(owner), account)
    {:ok, owner: owner, account: account, scope: scope}
  end

  defp req_opts(stub_name) do
    [
      secret_key: "rk_test_orders",
      api_version: "2026-12-16.endive",
      req_options: [plug: {Req.Test, stub_name}, retry: false]
    ]
  end

  defp insert_customer!(account, cus_id \\ "cus_order_1") do
    %Customer{}
    |> Customer.changeset(%{
      account_id: account.id,
      provider_customer_id: cus_id,
      livemode: false,
      email: "billing@ordercorp.test",
      name: account.name,
      currency: "usd"
    })
    |> Repo.insert!()
  end

  describe "one-time Checkout creation" do
    test "creates a mode=payment session even when the account has an active subscription",
         %{account: account, scope: scope} do
      customer = insert_customer!(account)

      %Subscription{}
      |> Subscription.changeset(%{
        account_id: account.id,
        customer_id: customer.id,
        provider_subscription_id: "sub_active_alongside",
        livemode: false,
        plan_key: "team",
        status: :active,
        provider_status: "active",
        currency: "usd"
      })
      |> Repo.insert!()

      Req.Test.stub(:order_checkout_stub, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        assert conn.request_path == "/v1/checkout/sessions"
        assert body =~ "mode=payment"
        assert body =~ "ui_mode=hosted"
        assert body =~ "line_items%5B0%5D%5Bprice%5D=price_credits_1000"
        assert body =~ "line_items%5B0%5D%5Bquantity%5D=2"
        assert body =~ "metadata%5Bproduct_key%5D=credits_1000"
        assert body =~ "payment_intent_data%5Bmetadata%5D%5Bproduct_key%5D=credits_1000"
        assert body =~ "automatic_tax%5Benabled%5D=true"
        assert body =~ "tax_id_collection%5Benabled%5D=true"
        assert body =~ "currency=eur"

        Req.Test.json(conn, %{
          "id" => "cs_test_order_1",
          "url" => "https://checkout.stripe.com/c/pay/cs_test_order_1"
        })
      end)

      assert {:ok, %{id: "cs_test_order_1", url: url}} =
               Orders.create_checkout_session(
                 scope,
                 "credits_1000",
                 [quantity: 2, currency: "eur"] ++ req_opts(:order_checkout_stub)
               )

      assert url == "https://checkout.stripe.com/c/pay/cs_test_order_1"
    end

    test "refuses impersonation, non-billing:manage roles, hidden products, and missing prices",
         %{account: account, owner: owner, scope: scope} do
      impersonated = %{scope | impersonator: %{user: user_fixture()}}

      assert {:error, :unauthorized} =
               Orders.create_checkout_session(impersonated, "credits_1000")

      admin = user_fixture()
      account_user_fixture(admin, account, :admin)
      {:ok, admin_scope} = Authorization.load_scope(Scope.for_user(admin), account)
      assert {:error, :unauthorized} = Orders.create_checkout_session(admin_scope, "credits_1000")

      assert {:error, :product_not_available} =
               Orders.create_checkout_session(scope, "legacy_pack")

      assert {:error, :unknown_product} = Orders.create_checkout_session(scope, "nope")

      PriceCache.clear()

      assert {:error, {:missing_prices, ["credits_1000_once"]}} =
               Orders.create_checkout_session(scope, "credits_1000")

      _ = owner
    end
  end

  describe "checkout return sync, delayed payments, and webhook replay idempotency" do
    test "grants base + bonus credits once across return sync and completed webhook replay",
         %{account: account, scope: scope} do
      customer = insert_customer!(account, "cus_ret_order")

      session_payload = %{
        "id" => "cs_test_pack_1",
        "mode" => "payment",
        "livemode" => false,
        "payment_status" => "paid",
        "currency" => "usd",
        "amount_total" => 4000,
        "client_reference_id" => account.id,
        "metadata" => %{
          "account_id" => account.id,
          "kind" => "one_time",
          "product_key" => "credits_1000",
          "quantity" => "2"
        },
        "customer" => %{
          "id" => customer.provider_customer_id,
          "livemode" => false,
          "email" => "billing@ordercorp.test",
          "name" => account.name,
          "metadata" => %{"account_id" => account.id}
        },
        "payment_intent" => %{
          "id" => "pi_pack_1",
          "latest_charge" => %{
            "id" => "ch_pack_1",
            "receipt_url" => "https://pay.stripe.com/receipts/ch_pack_1"
          }
        }
      }

      Req.Test.stub(:order_return_stub, fn conn ->
        assert conn.request_path == "/v1/checkout/sessions/cs_test_pack_1"
        Req.Test.json(conn, session_payload)
      end)

      assert {:ok, %{order: %Order{} = order}} =
               Checkout.complete_return(scope, "cs_test_pack_1", req_opts(:order_return_stub))

      assert order.status == :paid
      assert order.provider_payment_intent_id == "pi_pack_1"
      assert order.provider_charge_id == "ch_pack_1"
      assert order.receipt_url == "https://pay.stripe.com/receipts/ch_pack_1"
      assert order.quantity == 2
      assert order.credits_granted == 2400
      assert Credits.balance(account.id) == 2400

      # Replay via v2 thin webhook: must not create duplicate orders or double-grant credits.
      thin_event = %{
        "id" => "evt_order_completed_1",
        "type" => "v1.checkout.session.completed",
        "livemode" => false,
        "related_object" => %{
          "id" => "cs_test_pack_1",
          "type" => "checkout.session",
          "url" => "/v1/checkout/sessions/cs_test_pack_1"
        }
      }

      assert :ok ==
               WebhookHandler.handle_event(
                 %{payload: thin_event},
                 [livemode: false] ++ req_opts(:order_return_stub)
               )

      assert Credits.balance(account.id) == 2400
      assert length(Orders.list_orders(account.id)) == 1
      assert length(Credits.list_transactions(account.id)) == 2
    end

    test "handles delayed payment methods: pending -> async_payment_succeeded and async_payment_failed",
         %{account: account} do
      customer = insert_customer!(account, "cus_async_1")

      # 1. Completed with payment_status=unpaid -> :pending, 0 credits.
      Req.Test.stub(:async_pending_stub, fn conn ->
        Req.Test.json(conn, %{
          "id" => "cs_async_ok",
          "mode" => "payment",
          "livemode" => false,
          "payment_status" => "unpaid",
          "currency" => "eur",
          "amount_total" => 1900,
          "client_reference_id" => account.id,
          "customer" => customer.provider_customer_id,
          "payment_intent" => "pi_async_ok",
          "metadata" => %{"account_id" => account.id, "product_key" => "credits_1000"}
        })
      end)

      assert :ok ==
               WebhookHandler.handle_event(
                 %{
                   payload: %{
                     "id" => "evt_async_1",
                     "type" => "v1.checkout.session.completed",
                     "livemode" => false,
                     "related_object" => %{
                       "id" => "cs_async_ok",
                       "url" => "/v1/checkout/sessions/cs_async_ok"
                     }
                   }
                 },
                 [livemode: false] ++ req_opts(:async_pending_stub)
               )

      [pending] = Orders.list_orders(account.id)
      assert pending.status == :pending
      assert pending.credits_granted == 0
      assert Credits.balance(account.id) == 0

      # 2. async_payment_succeeded -> :paid, grants 1200 credits.
      Req.Test.stub(:async_paid_stub, fn conn ->
        Req.Test.json(conn, %{
          "id" => "cs_async_ok",
          "mode" => "payment",
          "livemode" => false,
          "payment_status" => "paid",
          "currency" => "eur",
          "amount_total" => 1900,
          "client_reference_id" => account.id,
          "customer" => customer.provider_customer_id,
          "payment_intent" => %{"id" => "pi_async_ok", "latest_charge" => "ch_async_ok"},
          "metadata" => %{"account_id" => account.id, "product_key" => "credits_1000"}
        })
      end)

      assert :ok ==
               WebhookHandler.handle_event(
                 %{
                   payload: %{
                     "id" => "evt_async_2",
                     "type" => "v1.checkout.session.async_payment_succeeded",
                     "livemode" => false,
                     "related_object" => %{
                       "id" => "cs_async_ok",
                       "url" => "/v1/checkout/sessions/cs_async_ok"
                     }
                   }
                 },
                 [livemode: false] ++ req_opts(:async_paid_stub)
               )

      paid = Repo.reload!(pending)
      assert paid.status == :paid
      assert paid.credits_granted == 1200
      assert Credits.balance(account.id) == 1200

      # 3. Separate session fails asynchronously -> :failed, no credits granted.
      Req.Test.stub(:async_fail_stub, fn conn ->
        Req.Test.json(conn, %{
          "id" => "cs_async_fail",
          "mode" => "payment",
          "livemode" => false,
          "payment_status" => "unpaid",
          "currency" => "eur",
          "amount_total" => 1900,
          "client_reference_id" => account.id,
          "customer" => customer.provider_customer_id,
          "payment_intent" => "pi_async_fail",
          "metadata" => %{"account_id" => account.id, "product_key" => "credits_1000"}
        })
      end)

      assert :ok ==
               WebhookHandler.handle_event(
                 %{
                   payload: %{
                     "id" => "evt_async_fail",
                     "type" => "v1.checkout.session.async_payment_failed",
                     "livemode" => false,
                     "related_object" => %{
                       "id" => "cs_async_fail",
                       "url" => "/v1/checkout/sessions/cs_async_fail"
                     }
                   }
                 },
                 [livemode: false] ++ req_opts(:async_fail_stub)
               )

      failed = Repo.get_by!(Order, provider_checkout_session_id: "cs_async_fail")
      assert failed.status == :failed
      assert failed.credits_granted == 0
      assert Credits.balance(account.id) == 1200
    end
  end

  describe "refunds and disputes via thin webhooks" do
    test "subscribes to charge, refund, and dispute thin event types" do
      types = WebhookHandler.subscribed_event_types()

      for expected <- [
            "v1.charge.refunded",
            "v1.refund.created",
            "v1.refund.succeeded",
            "v1.refund.failed",
            "v1.charge.dispute.created",
            "v1.charge.dispute.closed"
          ] do
        assert expected in types
      end
    end

    test "applies partial then full refund with proportional credit clawback and replay safety",
         %{account: account} do
      customer = insert_customer!(account, "cus_ref_1")

      {:ok, order} =
        Orders.sync_checkout_session(
          %{
            "id" => "cs_ref_1",
            "mode" => "payment",
            "livemode" => false,
            "payment_status" => "paid",
            "currency" => "usd",
            "amount_total" => 2000,
            "client_reference_id" => account.id,
            "customer" => customer.provider_customer_id,
            "payment_intent" => %{"id" => "pi_ref_1", "latest_charge" => "ch_ref_1"},
            "metadata" => %{"account_id" => account.id, "product_key" => "credits_1000"}
          },
          account_id: account.id
        )

      assert order.credits_granted == 1200
      assert Credits.balance(account.id) == 1200

      # 50% partial refund -> :partially_refunded, claw back 600 credits.
      Req.Test.stub(:partial_refund_stub, fn conn ->
        Req.Test.json(conn, %{
          "id" => "ch_ref_1",
          "payment_intent" => "pi_ref_1",
          "amount" => 2000,
          "amount_refunded" => 1000,
          "receipt_url" => "https://pay.stripe.com/receipts/ch_ref_1"
        })
      end)

      refund_event = %{
        "id" => "evt_charge_ref_1",
        "type" => "v1.charge.refunded",
        "livemode" => false,
        "related_object" => %{"id" => "ch_ref_1", "url" => "/v1/charges/ch_ref_1"}
      }

      assert :ok ==
               WebhookHandler.handle_event(
                 %{payload: refund_event},
                 [livemode: false] ++ req_opts(:partial_refund_stub)
               )

      order = Repo.reload!(order)
      assert order.status == :partially_refunded
      assert order.amount_refunded == 1000
      assert Credits.balance(account.id) == 600

      # Replaying the same refund event is a no-op.
      assert :ok ==
               WebhookHandler.handle_event(
                 %{payload: refund_event},
                 [livemode: false] ++ req_opts(:partial_refund_stub)
               )

      assert Credits.balance(account.id) == 600

      # Remaining 50% refunded via v1.refund.succeeded -> :refunded, claws back final 600.
      Req.Test.stub(:full_refund_stub, fn conn ->
        Req.Test.json(conn, %{
          "id" => "re_full_1",
          "charge" => %{
            "id" => "ch_ref_1",
            "payment_intent" => "pi_ref_1",
            "amount" => 2000,
            "amount_refunded" => 2000
          }
        })
      end)

      assert :ok ==
               WebhookHandler.handle_event(
                 %{
                   payload: %{
                     "id" => "evt_ref_full_1",
                     "type" => "v1.refund.succeeded",
                     "livemode" => false,
                     "related_object" => %{"id" => "re_full_1", "url" => "/v1/refunds/re_full_1"}
                   }
                 },
                 [livemode: false] ++ req_opts(:full_refund_stub)
               )

      order = Repo.reload!(order)
      assert order.status == :refunded
      assert order.amount_refunded == 2000
      assert Credits.balance(account.id) == 0

      # A late checkout.session.completed replay must not revert :refunded back to :paid.
      {:ok, replayed} =
        Orders.sync_checkout_session(
          %{
            "id" => "cs_ref_1",
            "mode" => "payment",
            "livemode" => false,
            "payment_status" => "paid",
            "currency" => "usd",
            "amount_total" => 2000,
            "client_reference_id" => account.id,
            "customer" => customer.provider_customer_id,
            "payment_intent" => "pi_ref_1",
            "metadata" => %{"account_id" => account.id, "product_key" => "credits_1000"}
          },
          account_id: account.id
        )

      assert replayed.status == :refunded
      assert Credits.balance(account.id) == 0

      refund_tx_count =
        from(t in CreditTransaction, where: t.order_id == ^order.id and t.kind == :refund)
        |> Repo.aggregate(:count)

      assert refund_tx_count == 2
    end

    test "ignores refunds for unknown non-order charges (such as subscription invoices)" do
      Req.Test.stub(:unknown_charge_stub, fn conn ->
        Req.Test.json(conn, %{
          "id" => "ch_sub_invoice",
          "payment_intent" => "pi_sub_invoice",
          "amount" => 4900,
          "amount_refunded" => 4900
        })
      end)

      assert :ignore ==
               WebhookHandler.handle_event(
                 %{
                   payload: %{
                     "id" => "evt_sub_ref",
                     "type" => "v1.charge.refunded",
                     "livemode" => false,
                     "related_object" => %{
                       "id" => "ch_sub_invoice",
                       "url" => "/v1/charges/ch_sub_invoice"
                     }
                   }
                 },
                 [livemode: false] ++ req_opts(:unknown_charge_stub)
               )
    end

    test "marks order disputed, restores on won dispute, and claws back credits on lost dispute",
         %{account: account} do
      customer = insert_customer!(account, "cus_disp_1")

      {:ok, order} =
        Orders.sync_checkout_session(
          %{
            "id" => "cs_disp_1",
            "mode" => "payment",
            "livemode" => false,
            "payment_status" => "paid",
            "currency" => "usd",
            "amount_total" => 2000,
            "client_reference_id" => account.id,
            "customer" => customer.provider_customer_id,
            "payment_intent" => %{"id" => "pi_disp_1", "latest_charge" => "ch_disp_1"},
            "metadata" => %{"account_id" => account.id, "product_key" => "credits_1000"}
          },
          account_id: account.id
        )

      assert Credits.balance(account.id) == 1200

      # Dispute created -> :disputed, credits remain intact until closed.
      Req.Test.stub(:disp_created_stub, fn conn ->
        Req.Test.json(conn, %{
          "id" => "dp_1",
          "charge" => "ch_disp_1",
          "payment_intent" => "pi_disp_1",
          "status" => "needs_response"
        })
      end)

      assert :ok ==
               WebhookHandler.handle_event(
                 %{
                   payload: %{
                     "id" => "evt_dp_created",
                     "type" => "v1.charge.dispute.created",
                     "livemode" => false,
                     "related_object" => %{"id" => "dp_1", "url" => "/v1/disputes/dp_1"}
                   }
                 },
                 [livemode: false] ++ req_opts(:disp_created_stub)
               )

      assert Repo.reload!(order).status == :disputed
      assert Credits.balance(account.id) == 1200

      # Dispute won -> restored to :paid.
      Req.Test.stub(:disp_won_stub, fn conn ->
        Req.Test.json(conn, %{
          "id" => "dp_1",
          "charge" => "ch_disp_1",
          "payment_intent" => "pi_disp_1",
          "status" => "won"
        })
      end)

      assert :ok ==
               WebhookHandler.handle_event(
                 %{
                   payload: %{
                     "id" => "evt_dp_won",
                     "type" => "v1.charge.dispute.closed",
                     "livemode" => false,
                     "related_object" => %{"id" => "dp_1", "url" => "/v1/disputes/dp_1"}
                   }
                 },
                 [livemode: false] ++ req_opts(:disp_won_stub)
               )

      assert Repo.reload!(order).status == :paid
      assert Credits.balance(account.id) == 1200

      # Dispute lost -> stays :disputed and claws back all 1200 granted credits.
      Req.Test.stub(:disp_lost_stub, fn conn ->
        Req.Test.json(conn, %{
          "id" => "dp_2",
          "charge" => "ch_disp_1",
          "payment_intent" => "pi_disp_1",
          "status" => "lost"
        })
      end)

      assert :ok ==
               WebhookHandler.handle_event(
                 %{
                   payload: %{
                     "id" => "evt_dp_lost",
                     "type" => "v1.charge.dispute.closed",
                     "livemode" => false,
                     "related_object" => %{"id" => "dp_2", "url" => "/v1/disputes/dp_2"}
                   }
                 },
                 [livemode: false] ++ req_opts(:disp_lost_stub)
               )

      assert Repo.reload!(order).status == :disputed
      assert Credits.balance(account.id) == 0
    end

    test "handles early refund retry, atomic expanded refund on checkout, partial dispute, replay preservation, bigint, and bad UUID",
         %{account: account} do
      # Non-UUID client_reference_id fails permanently without CastError
      assert {:error, :permanent, :unknown_account} =
               Orders.sync_checkout_session(%{
                 "id" => "cs_guest_bad_uuid",
                 "mode" => "payment",
                 "payment_status" => "paid",
                 "client_reference_id" => "not-a-uuid",
                 "metadata" => %{}
               })

      # Early refund for a one-time checkout charge before order exists returns retryable :order_not_ready
      assert {:error, :order_not_ready} =
               Orders.sync_charge_refund(%{
                 "id" => "ch_early_ref",
                 "payment_intent" => "pi_early_ref",
                 "amount" => 2000,
                 "amount_refunded" => 2000,
                 "refunded" => true,
                 "invoice" => nil,
                 "metadata" => %{"kind" => "one_time", "product_key" => "credits_1000"}
               })

      customer =
        %Customer{}
        |> Customer.changeset(%{
          account_id: account.id,
          provider_customer_id: "cus_ord_reg_1",
          livemode: false
        })
        |> Repo.insert!()

      # Checkout with expanded already-refunded charge + > int4 IDR presentment_amount (2.4B)
      {:ok, refunded_order} =
        Orders.sync_checkout_session(%{
          "id" => "cs_early_ref_1",
          "mode" => "payment",
          "payment_status" => "paid",
          "status" => "complete",
          "amount_total" => 2000,
          "currency" => "usd",
          "customer" => customer.provider_customer_id,
          "presentment_details" => %{
            "presentment_currency" => "idr",
            "presentment_amount" => 2_400_000_000
          },
          "client_reference_id" => account.id,
          "metadata" => %{"account_id" => account.id, "product_key" => "credits_1000"},
          "payment_intent" => %{
            "id" => "pi_early_ref",
            "latest_charge" => %{
              "id" => "ch_early_ref",
              "amount" => 2000,
              "amount_refunded" => 2000,
              "refunded" => true,
              "receipt_url" => "https://pay.stripe.com/receipts/early_ref"
            }
          }
        })

      assert refunded_order.presentment_amount == 2_400_000_000
      assert refunded_order.status == :refunded
      assert refunded_order.amount_refunded == 2000
      assert Credits.balance(account.id) == 0

      # Paid credit order with 1200 credits; catalog later doubles to 2400 -> replay preserves 1200!
      {:ok, paid_order} =
        Orders.sync_checkout_session(%{
          "id" => "cs_replay_preserve",
          "mode" => "payment",
          "payment_status" => "paid",
          "status" => "complete",
          "amount_total" => 10_000,
          "currency" => "usd",
          "customer" => customer.provider_customer_id,
          "client_reference_id" => account.id,
          "metadata" => %{"account_id" => account.id, "product_key" => "credits_1000"},
          "payment_intent" => %{
            "id" => "pi_replay_1",
            "latest_charge" => %{
              "id" => "ch_replay_1",
              "amount" => 10_000,
              "amount_refunded" => 0,
              "refunded" => false
            }
          }
        })

      assert paid_order.credits_granted == 1200
      assert Credits.balance(account.id) == 1200

      inflated_config =
        Keyword.put(@catalog_config, :products,
          credits_1000: [
            name: "1,000 Credit Pack",
            price: "credits_1000_once",
            credits: 2000,
            bonus_credits: 400
          ]
        )

      {:ok, replayed} =
        Orders.sync_checkout_session(
          %{
            "id" => "cs_replay_preserve",
            "mode" => "payment",
            "payment_status" => "paid",
            "status" => "complete",
            "amount_total" => 10_000,
            "currency" => "usd",
            "customer" => customer.provider_customer_id,
            "client_reference_id" => account.id,
            "metadata" => %{"account_id" => account.id, "product_key" => "credits_1000"}
          },
          config: inflated_config
        )

      assert replayed.credits_granted == 1200
      assert Credits.balance(account.id) == 1200

      # Delayed v1.charge.dispute.created for a "won" dispute keeps order :paid
      assert {:ok, won_order} =
               Orders.sync_dispute(
                 %{
                   "id" => "dp_won_delayed",
                   "charge" => "ch_replay_1",
                   "payment_intent" => "pi_replay_1",
                   "status" => "won",
                   "amount" => 1000
                 },
                 "v1.charge.dispute.created"
               )

      assert won_order.status == :paid

      # Partial refund ($25 of $100 -> 300 credits clawed back), then partial lost dispute ($10 of $100 -> 120 more)
      assert {:ok, _} =
               Orders.sync_charge_refund(%{
                 "id" => "ch_replay_1",
                 "payment_intent" => "pi_replay_1",
                 "amount" => 10_000,
                 "amount_refunded" => 2500,
                 "refunded" => false
               })

      assert Credits.balance(account.id) == 900

      assert {:ok, disputed} =
               Orders.sync_dispute(
                 %{
                   "id" => "dp_partial_lost",
                   "charge" => "ch_replay_1",
                   "payment_intent" => "pi_replay_1",
                   "status" => "lost",
                   "amount" => 1000
                 },
                 "v1.charge.dispute.closed"
               )

      assert disputed.status == :disputed
      # Cumulative target: (2500 + 1000) / 10000 * 1200 = 420 -> remaining balance 780!
      assert Credits.balance(account.id) == 780

      # v1.refund.failed logs a warning and returns :ok; unexpanded string charge ID refetches charge
      Req.Test.stub(:charge_str_stub, fn conn ->
        case conn.request_path do
          "/v1/refunds/re_fail_1" ->
            Req.Test.json(conn, %{
              "id" => "re_fail_1",
              "status" => "failed",
              "failure_reason" => "expired_or_canceled_card"
            })

          "/v1/refunds/re_str_1" ->
            Req.Test.json(conn, %{"id" => "re_str_1", "charge" => "ch_replay_1"})

          "/v1/charges/ch_replay_1" ->
            Req.Test.json(conn, %{
              "id" => "ch_replay_1",
              "payment_intent" => "pi_replay_1",
              "amount" => 10_000,
              "amount_refunded" => 5000,
              "refunded" => false
            })
        end
      end)

      ExUnit.CaptureLog.capture_log(fn ->
        assert :ok ==
                 WebhookHandler.handle_event(
                   %{
                     payload: %{
                       "id" => "evt_re_fail",
                       "type" => "v1.refund.failed",
                       "livemode" => false,
                       "related_object" => %{
                         "id" => "re_fail_1",
                         "url" => "/v1/refunds/re_fail_1"
                       }
                     }
                   },
                   [livemode: false] ++ req_opts(:charge_str_stub)
                 )
      end)

      assert :ok ==
               WebhookHandler.handle_event(
                 %{
                   payload: %{
                     "id" => "evt_re_str",
                     "type" => "v1.refund.succeeded",
                     "livemode" => false,
                     "related_object" => %{"id" => "re_str_1", "url" => "/v1/refunds/re_str_1"}
                   }
                 },
                 [livemode: false] ++ req_opts(:charge_str_stub)
               )

      assert Repo.reload!(paid_order).amount_refunded == 5000
      # Refund alone targets 600; cumulative clawback now 600 -> balance 600
      assert Credits.balance(account.id) == 600
    end
  end
end
