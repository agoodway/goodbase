defmodule GoodBase.Payments.DunningAndTaxTest do
  use GoodBase.PaymentsWeb.ConnCase, async: false

  import GoodBase.AccountsFixtures
  import Phoenix.LiveViewTest

  alias GoodBase.{Accounts, Authorization, Repo, TestEnv}
  alias GoodBase.Accounts.Scope
  alias GoodBase.Payments

  alias GoodBase.Payments.{
    Customer,
    Entitlements,
    Invoice,
    PriceCache,
    Queries,
    Subscription,
    Tax
  }

  alias GoodBase.Payments.Stripe.Events.Customer, as: CustomerEvent
  alias GoodBase.PaymentsWeb.{RequireSubscription, TopBar}
  alias Plug.Conn.Query

  @catalog_config [
    free_plan: "free",
    default_currency: "usd",
    currencies: ["usd", "eur"],
    plans: [
      free: [profile: "standard"],
      team: [
        profile: "pro",
        prices: [base: "team_monthly", seat: "team_seat_monthly"],
        seats: :auto
      ],
      scale: [
        profile: "scale",
        prices: [base: "scale_monthly"]
      ]
    ],
    checkout: [automatic_tax: true, tax_id_collection: true, allow_promotion_codes: true],
    past_due_grace_days: 7
  ]

  setup do
    TestEnv.put_env_on_exit(:goodbase_payments, GoodBase.Payments, @catalog_config)
    PriceCache.clear()

    owner = user_fixture()
    {:ok, account} = Accounts.create_account_with_owner(%{name: "Dunning Org"}, owner)
    {:ok, owner_scope} = Authorization.load_scope(Scope.for_user(owner), account)

    %{owner: owner, account: account, owner_scope: owner_scope}
  end

  describe "dunning immediate open-invoice retry" do
    test "retries open invoices when a payment method is attached", %{account: account} do
      customer =
        %Customer{}
        |> Customer.changeset(%{
          account_id: account.id,
          provider_customer_id: "cus_dun_1",
          livemode: false
        })
        |> Repo.insert!()

      invoice =
        %Invoice{}
        |> Invoice.changeset(%{
          account_id: account.id,
          customer_id: customer.id,
          provider_invoice_id: "in_open_dun_1",
          livemode: false,
          status: "open",
          currency: "usd",
          amount_due: 4900,
          amount_paid: 0,
          collection_method: "charge_automatically",
          attempt_count: 1,
          hosted_invoice_url: "https://invoice.stripe.com/i/dun_1"
        })
        |> Repo.insert!()

      test_pid = self()

      Req.Test.stub(GoodBase.Payments.Stripe, fn conn ->
        case {conn.method, conn.request_path} do
          {"GET", "/v1/payment_methods/pm_new_1"} ->
            Req.Test.json(conn, %{"id" => "pm_new_1", "customer" => "cus_dun_1"})

          {"GET", "/v1/customers/cus_dun_1"} ->
            Req.Test.json(conn, %{
              "id" => "cus_dun_1",
              "livemode" => false,
              "metadata" => %{"account_id" => account.id}
            })

          {"POST", "/v1/invoices/in_open_dun_1/pay"} ->
            {:ok, body, conn} = Plug.Conn.read_body(conn)
            send(test_pid, {:paid_invoice_req, conn.req_headers, Query.decode(body)})

            Req.Test.json(conn, %{
              "id" => "in_open_dun_1",
              "customer" => "cus_dun_1",
              "livemode" => false,
              "status" => "paid",
              "currency" => "usd",
              "amount_due" => 4900,
              "amount_paid" => 4900
            })
        end
      end)

      payload = %{
        "id" => "evt_pm_attach_1",
        "type" => "v1.payment_method.attached",
        "livemode" => false,
        "related_object" => %{"id" => "pm_new_1", "url" => "/v1/payment_methods/pm_new_1"}
      }

      assert :ok = CustomerEvent.handle(payload, lock: false)
      assert Repo.reload!(invoice).status == "paid"
      assert Repo.reload!(invoice).amount_paid == 4900

      assert_received {:paid_invoice_req, headers, body_params}
      assert body_params["payment_method"] == "pm_new_1"

      assert List.keyfind(headers, "idempotency-key", 0) ==
               {"idempotency-key", "pay:in_open_dun_1:pm_new_1"}
    end

    test "skips send_invoice and never-failed open invoices and redacts 402 client_secret logs",
         %{account: account} do
      customer =
        %Customer{}
        |> Customer.changeset(%{
          account_id: account.id,
          provider_customer_id: "cus_dun_filter",
          livemode: false
        })
        |> Repo.insert!()

      # Manual send_invoice (must NOT be charged)
      %Invoice{}
      |> Invoice.changeset(%{
        account_id: account.id,
        customer_id: customer.id,
        provider_invoice_id: "in_manual_1",
        livemode: false,
        status: "open",
        currency: "usd",
        amount_due: 5000,
        amount_paid: 0,
        collection_method: "send_invoice",
        attempt_count: 1
      })
      |> Repo.insert!()

      # Auto invoice with zero failed attempts (not overdue / never failed)
      %Invoice{}
      |> Invoice.changeset(%{
        account_id: account.id,
        customer_id: customer.id,
        provider_invoice_id: "in_fresh_open_1",
        livemode: false,
        status: "open",
        currency: "usd",
        amount_due: 5000,
        amount_paid: 0,
        collection_method: "charge_automatically",
        attempt_count: 0
      })
      |> Repo.insert!()

      # Eligible failed auto invoice that returns 402 with sensitive client_secret
      %Invoice{}
      |> Invoice.changeset(%{
        account_id: account.id,
        customer_id: customer.id,
        provider_invoice_id: "in_failed_auto_1",
        livemode: false,
        status: "open",
        currency: "usd",
        amount_due: 5000,
        amount_paid: 0,
        collection_method: "charge_automatically",
        attempt_count: 1
      })
      |> Repo.insert!()

      test_pid = self()

      Req.Test.stub(GoodBase.Payments.Stripe, fn conn ->
        case {conn.method, conn.request_path} do
          {"GET", "/v1/customers/cus_dun_filter"} ->
            Req.Test.json(conn, %{
              "id" => "cus_dun_filter",
              "livemode" => false,
              "metadata" => %{"account_id" => account.id},
              "invoice_settings" => %{"default_payment_method" => "pm_filter_1"}
            })

          {"POST", "/v1/invoices/" <> rest} ->
            send(test_pid, {:attempted_pay, rest})

            conn
            |> Plug.Conn.put_status(402)
            |> Req.Test.json(%{
              "error" => %{
                "type" => "card_error",
                "code" => "authentication_required",
                "message" => "Authentication required",
                "payment_intent" => %{
                  "client_secret" => "pi_secret_DO_NOT_LOG_12345"
                }
              }
            })
        end
      end)

      payload = %{
        "id" => "evt_inv_filter_1",
        "type" => "v1.customer.invoice_settings_changed",
        "livemode" => false,
        "related_object" => %{
          "id" => "cus_dun_filter",
          "url" => "/v1/customers/cus_dun_filter"
        }
      }

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert :ok = CustomerEvent.handle(payload, lock: false)
        end)

      assert_received {:attempted_pay, "in_failed_auto_1/pay"}
      refute_received {:attempted_pay, "in_manual_1/pay"}
      refute_received {:attempted_pay, "in_fresh_open_1/pay"}
      refute log =~ "pi_secret_DO_NOT_LOG_12345"
    end

    test "skips card decline without failing customer sync and returns transient 500 for retry",
         %{account: account} do
      customer =
        %Customer{}
        |> Customer.changeset(%{
          account_id: account.id,
          provider_customer_id: "cus_dun_2",
          livemode: false
        })
        |> Repo.insert!()

      %Invoice{}
      |> Invoice.changeset(%{
        account_id: account.id,
        customer_id: customer.id,
        provider_invoice_id: "in_open_dun_2",
        livemode: false,
        status: "open",
        currency: "usd",
        amount_due: 4900,
        amount_paid: 0,
        collection_method: "charge_automatically",
        attempt_count: 1
      })
      |> Repo.insert!()

      Req.Test.stub(GoodBase.Payments.Stripe, fn conn ->
        case {conn.method, conn.request_path} do
          {"GET", "/v1/customers/cus_dun_2"} ->
            Req.Test.json(conn, %{
              "id" => "cus_dun_2",
              "livemode" => false,
              "metadata" => %{"account_id" => account.id},
              "invoice_settings" => %{"default_payment_method" => "pm_declined_1"}
            })

          {"POST", "/v1/invoices/in_open_dun_2/pay"} ->
            conn
            |> Plug.Conn.put_status(402)
            |> Req.Test.json(%{
              "error" => %{
                "type" => "card_error",
                "code" => "card_declined",
                "message" => "Declined"
              }
            })
        end
      end)

      payload = %{
        "id" => "evt_inv_settings_1",
        "type" => "v1.customer.invoice_settings_changed",
        "livemode" => false,
        "related_object" => %{"id" => "cus_dun_2", "url" => "/v1/customers/cus_dun_2"}
      }

      assert :ok = CustomerEvent.handle(payload, lock: false)

      Req.Test.stub(GoodBase.Payments.Stripe, fn conn ->
        case {conn.method, conn.request_path} do
          {"GET", "/v1/customers/cus_dun_2"} ->
            Req.Test.json(conn, %{
              "id" => "cus_dun_2",
              "livemode" => false,
              "metadata" => %{"account_id" => account.id},
              "invoice_settings" => %{"default_payment_method" => "pm_retry_500"}
            })

          {"POST", "/v1/invoices/in_open_dun_2/pay"} ->
            conn
            |> Plug.Conn.put_status(500)
            |> Req.Test.json(%{"error" => %{"type" => "api_error", "message" => "Unavailable"}})
        end
      end)

      assert {:error, %{status: 500, transient?: true}} =
               CustomerEvent.handle(payload, lock: false)
    end
  end

  describe "Stripe Tax validation" do
    test "flags missing or unspecified tax_behavior on root price and currency_options" do
      PriceCache.put_prices([
        %{
          "id" => "price_tax_bad",
          "lookup_key" => "team_monthly",
          "currency" => "usd",
          "unit_amount" => 4900,
          "tax_behavior" => "exclusive",
          "currency_options" => %{
            "usd" => %{"unit_amount" => 4900, "tax_behavior" => "exclusive"},
            "eur" => %{"unit_amount" => 4500, "tax_behavior" => "unspecified"}
          }
        },
        %{
          "id" => "price_tax_missing",
          "lookup_key" => "scale_monthly",
          "currency" => "usd",
          "unit_amount" => 19_900,
          "currency_options" => %{
            "usd" => %{"unit_amount" => 19_900},
            "eur" => %{"unit_amount" => 18_500, "tax_behavior" => "inclusive"}
          }
        }
      ])

      assert {:warning, issues} = Tax.validate_cached_prices(log: false)

      assert %{lookup_key: "team_monthly", currency: "eur", tax_behavior: "unspecified"} in issues
      assert %{lookup_key: "scale_monthly", currency: "usd", tax_behavior: nil} in issues
      assert length(issues) == 2

      # Disabled automatic_tax returns :ok even with unspecified prices.
      disabled_cfg = Keyword.put(@catalog_config, :checkout, automatic_tax: false)
      assert {:ok, []} = Tax.validate_cached_prices(config: disabled_cfg, log: false)
    end

    test "passes when every price and currency option declares inclusive or exclusive" do
      PriceCache.put_prices([
        %{
          "id" => "price_tax_ok",
          "lookup_key" => "team_monthly",
          "currency" => "usd",
          "unit_amount" => 4900,
          "tax_behavior" => "exclusive",
          "currency_options" => %{
            "usd" => %{"unit_amount" => 4900, "tax_behavior" => "exclusive"},
            "eur" => %{"unit_amount" => 4500, "tax_behavior" => "inclusive"}
          }
        }
      ])

      assert {:ok, []} = Tax.validate_cached_prices(log: false)
    end
  end

  describe "entitlement helpers and paywalls" do
    test "resolves plan_key and entitled? across free, active, and expired states", %{
      account: account
    } do
      assert Payments.plan_key(account.id) == "free"
      refute Payments.entitled?(account.id, :active)
      assert Payments.entitled?(account.id, plans: [:free, :team])
      refute Payments.entitled?(account.id, {:plan, "team"})

      customer =
        %Customer{}
        |> Customer.changeset(%{
          account_id: account.id,
          provider_customer_id: "cus_ent_1",
          livemode: false
        })
        |> Repo.insert!()

      sub =
        %Subscription{}
        |> Subscription.changeset(%{
          account_id: account.id,
          customer_id: customer.id,
          provider_subscription_id: "sub_ent_1",
          livemode: false,
          plan_key: "team",
          status: :active,
          provider_status: "active"
        })
        |> Repo.insert!()

      assert Payments.plan_key(account.id) == "team"
      assert Payments.entitled?(account.id, :active)
      assert Payments.entitled?(account.id, {:plan, "team"})
      refute Payments.entitled?(account.id, plans: ["scale"])

      # Past due outside grace window falls back to free plan.
      sub
      |> Subscription.changeset(%{
        status: :past_due,
        provider_status: "past_due",
        past_due_since: DateTime.add(DateTime.utc_now(), -10 * 86_400, :second)
      })
      |> Repo.update!()

      assert Entitlements.plan_key(account.id) == "free"
      refute Entitlements.entitled?(account.id, :active)
    end

    test "RequireSubscription LiveView hook and Plug enforce plans, fail closed, and route by billing:view",
         %{
           account: account,
           owner_scope: owner_scope,
           conn: conn
         } do
      # Fails closed when :current_account is missing.
      empty_socket = %Phoenix.LiveView.Socket{assigns: %{__changed__: %{}, flash: %{}}}

      assert_raise ArgumentError, ~r/needs an account/, fn ->
        RequireSubscription.on_mount(:active, %{}, %{}, empty_socket)
      end

      assert_raise ArgumentError, ~r/needs an account/, fn ->
        RequireSubscription.call(conn, RequireSubscription.init(requirement: :active))
      end

      # Plug option validation maps :plan / :plans and rejects unknown or conflicting keys.
      assert Keyword.fetch!(RequireSubscription.init(plan: "scale"), :requirement) ==
               {:plan, "scale"}

      assert Keyword.fetch!(RequireSubscription.init(plans: ["team", "scale"]), :requirement) ==
               [plans: ["team", "scale"]]

      assert_raise ArgumentError, fn -> RequireSubscription.init(unknown: true) end

      assert_raise ArgumentError, fn ->
        RequireSubscription.init(plan: "scale", plans: ["team"])
      end

      # Owner with billing:view redirects to /billing.
      owner_socket = %Phoenix.LiveView.Socket{
        assigns: %{
          __changed__: %{},
          current_account: account,
          current_scope: owner_scope,
          flash: %{}
        }
      }

      assert {:halt, redirected_socket} =
               RequireSubscription.on_mount(:active, %{}, %{}, owner_socket)

      assert {:redirect, %{to: to}} = redirected_socket.redirected
      assert to == "/dashboard/accounts/#{account.slug}/billing"

      # Regular member without billing:view redirects to account home with actionable message.
      member = user_fixture()

      member_role =
        Enum.find(Authorization.list_roles(owner_scope), &(&1.template_key == "member"))

      {:ok, _} = Accounts.invite_user_to_account(owner_scope, member.email, [member_role.id])
      {:ok, member_scope} = Authorization.load_scope(Scope.for_user(member), account)

      member_socket = %Phoenix.LiveView.Socket{
        assigns: %{
          __changed__: %{},
          current_account: account,
          current_scope: member_scope,
          flash: %{}
        }
      }

      assert {:halt, member_redirected} =
               RequireSubscription.on_mount(:active, %{}, %{}, member_socket)

      assert {:redirect, %{to: member_to}} = member_redirected.redirected
      assert member_to == "/dashboard/accounts/#{account.slug}"
      assert member_redirected.assigns.flash["error"] =~ "Contact an account owner or admin"

      plug_opts = RequireSubscription.init(requirement: :active)

      halted_conn =
        conn
        |> Phoenix.ConnTest.init_test_session(%{})
        |> Phoenix.Controller.fetch_flash()
        |> Plug.Conn.assign(:current_account, account)
        |> Plug.Conn.assign(:current_scope, owner_scope)
        |> RequireSubscription.call(plug_opts)

      assert halted_conn.halted
      assert redirected_to(halted_conn) == "/dashboard/accounts/#{account.slug}/billing"

      # Add active "team" subscription -> :active passes, plan: "scale" denies!
      customer =
        %Customer{}
        |> Customer.changeset(%{
          account_id: account.id,
          provider_customer_id: "cus_paywall_1",
          livemode: false
        })
        |> Repo.insert!()

      %Subscription{}
      |> Subscription.changeset(%{
        account_id: account.id,
        customer_id: customer.id,
        provider_subscription_id: "sub_paywall_1",
        livemode: false,
        plan_key: "team",
        status: :active,
        provider_status: "active"
      })
      |> Repo.insert!()

      assert {:cont, ^owner_socket} =
               RequireSubscription.on_mount(:active, %{}, %{}, owner_socket)

      allowed_conn =
        conn
        |> Phoenix.ConnTest.init_test_session(%{})
        |> Phoenix.Controller.fetch_flash()
        |> Plug.Conn.assign(:current_account, account)
        |> Plug.Conn.assign(:current_scope, owner_scope)
        |> RequireSubscription.call(plug_opts)

      refute allowed_conn.halted

      scale_opts = RequireSubscription.init(plan: "scale")

      denied_scale_conn =
        conn
        |> Phoenix.ConnTest.init_test_session(%{})
        |> Phoenix.Controller.fetch_flash()
        |> Plug.Conn.assign(:current_account, account)
        |> Plug.Conn.assign(:current_scope, owner_scope)
        |> RequireSubscription.call(scale_opts)

      assert denied_scale_conn.halted
      assert redirected_to(denied_scale_conn) == "/dashboard/accounts/#{account.slug}/billing"
    end
  end

  describe "dashboard top bar dunning banner" do
    test "renders past-due and paused banners for billing:view and hides for active or unauthorized",
         %{account: account, owner_scope: owner_scope} do
      # Free account renders nothing.
      assert String.trim(
               render_component(&TopBar.billing_banner/1,
                 current_scope: owner_scope,
                 current_account: account
               )
             ) == ""

      customer =
        %Customer{}
        |> Customer.changeset(%{
          account_id: account.id,
          provider_customer_id: "cus_top_1",
          livemode: false
        })
        |> Repo.insert!()

      sub =
        %Subscription{}
        |> Subscription.changeset(%{
          account_id: account.id,
          customer_id: customer.id,
          provider_subscription_id: "sub_top_1",
          livemode: false,
          plan_key: "team",
          status: :past_due,
          provider_status: "past_due"
        })
        |> Repo.insert!()

      %Invoice{}
      |> Invoice.changeset(%{
        account_id: account.id,
        customer_id: customer.id,
        subscription_id: sub.id,
        provider_invoice_id: "in_top_1",
        livemode: false,
        status: "open",
        currency: "usd",
        amount_due: 4900,
        amount_paid: 0,
        hosted_invoice_url: "https://invoice.stripe.com/i/top_1"
      })
      |> Repo.insert!()

      past_due_html =
        render_component(&TopBar.billing_banner/1,
          current_scope: owner_scope,
          current_account: account
        )

      assert past_due_html =~ "Payment failed, pay invoice"
      assert past_due_html =~ "https://invoice.stripe.com/i/top_1"

      # Regular member without billing:view sees nothing.
      member = user_fixture()

      member_role =
        Enum.find(Authorization.list_roles(owner_scope), &(&1.template_key == "member"))

      {:ok, _} = Accounts.invite_user_to_account(owner_scope, member.email, [member_role.id])
      {:ok, member_scope} = Authorization.load_scope(Scope.for_user(member), account)

      assert String.trim(
               render_component(&TopBar.billing_banner/1,
                 current_scope: member_scope,
                 current_account: account
               )
             ) == ""

      # Paused subscription renders Plan paused link to billing page.
      sub
      |> Subscription.changeset(%{status: :paused, provider_status: "paused"})
      |> Repo.update!()

      paused_html =
        render_component(&TopBar.billing_banner/1,
          current_scope: owner_scope,
          current_account: account
        )

      assert paused_html =~ "Plan paused"
      assert paused_html =~ "/dashboard/accounts/#{account.slug}/billing"
      assert paused_html =~ ~s(aria-label="Plan paused")
      assert paused_html =~ "hidden whitespace-nowrap sm:inline"
      assert paused_html =~ "text-base-content"

      assert %{status: :paused, hosted_invoice_url: nil} =
               Queries.top_bar_banner_state(account.id)
    end
  end
end
