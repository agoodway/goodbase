defmodule GoodBase.Payments.UsageReporterTest do
  use GoodBase.PaymentsWeb.ConnCase, async: false

  import GoodBase.AccountsFixtures

  alias GoodBase.{Accounts, Authorization, Repo, TestEnv}
  alias GoodBase.Accounts.Scope

  alias GoodBase.Payments.{
    Checkout,
    Customer,
    PriceCache,
    Subscription,
    SubscriptionItem,
    UsageReport,
    UsageReporter,
    UsageReportJob
  }

  alias GoodBase.Payments.Stripe.Events.{Invoice, Meter}
  alias Plug.Conn.Query

  @catalog_config [
    free_plan: "free",
    default_currency: "usd",
    currencies: ["usd"],
    plans: [
      free: [profile: "standard"],
      scale: [
        profile: "pro",
        prices: [base: "scale_monthly", metered: [exports: "exports_overage"]],
        seats: :capped
      ],
      scale_trial: [
        profile: "pro",
        prices: [base: "scale_trial_monthly", metered: [exports: "exports_trial_overage"]],
        trial_days: 14
      ]
    ]
  ]

  setup do
    TestEnv.put_env_on_exit(:goodbase_payments, GoodBase.Payments, @catalog_config)
    PriceCache.clear()

    owner = user_fixture()
    {:ok, account} = Accounts.create_account_with_owner(%{name: "Meter Org"}, owner)
    {:ok, owner_scope} = Authorization.load_scope(Scope.for_user(owner), account)

    %{owner: owner, account: account, owner_scope: owner_scope}
  end

  defp insert_metered_subscription(account) do
    customer =
      %Customer{}
      |> Customer.changeset(%{
        account_id: account.id,
        provider_customer_id: "cus_meter_1",
        livemode: false
      })
      |> Repo.insert!()

    sub =
      %Subscription{}
      |> Subscription.changeset(%{
        account_id: account.id,
        customer_id: customer.id,
        provider_subscription_id: "sub_meter_1",
        livemode: false,
        plan_key: "scale",
        status: :active,
        provider_status: "active"
      })
      |> Repo.insert!()

    %SubscriptionItem{}
    |> SubscriptionItem.changeset(%{
      subscription_id: sub.id,
      provider_item_id: "si_meter_1",
      provider_price_id: "price_exports_overage",
      role: :metered,
      quantity: 1
    })
    |> Repo.insert!()

    {customer, sub}
  end

  describe "checkout billing_cycle_anchor for metered plans" do
    test "anchors metered subscriptions to the 1st of next UTC month unless trial_days is set", %{
      owner_scope: scope
    } do
      PriceCache.put_prices([
        %{
          "id" => "price_scale_base",
          "lookup_key" => "scale_monthly",
          "currency" => "usd",
          "unit_amount" => 9900
        },
        %{
          "id" => "price_exports_overage",
          "lookup_key" => "exports_overage",
          "currency" => "usd",
          "unit_amount" => 10
        },
        %{
          "id" => "price_scale_trial_base",
          "lookup_key" => "scale_trial_monthly",
          "currency" => "usd",
          "unit_amount" => 9900
        },
        %{
          "id" => "price_exports_trial_overage",
          "lookup_key" => "exports_trial_overage",
          "currency" => "usd",
          "unit_amount" => 10
        }
      ])

      test_pid = self()
      now = ~U[2026-12-15 10:00:00Z]
      expected_anchor = ~U[2027-01-01 00:00:00Z] |> DateTime.to_unix() |> Integer.to_string()

      Req.Test.stub(GoodBase.Payments.Stripe, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)

        case conn.request_path do
          "/v1/customers" ->
            Req.Test.json(conn, %{"id" => "cus_anchor_1", "livemode" => false})

          "/v1/checkout/sessions" ->
            send(test_pid, {:checkout_params, Query.decode(body)})

            Req.Test.json(conn, %{
              "id" => "cs_anchor_1",
              "url" => "https://checkout.stripe.com/c/1"
            })
        end
      end)

      assert {:ok, %{id: "cs_anchor_1"}} = Checkout.create_session(scope, "scale", now: now)
      assert_received {:checkout_params, params}
      assert get_in(params, ["subscription_data", "billing_cycle_anchor"]) == expected_anchor

      assert {:ok, %{id: "cs_anchor_1"}} = Checkout.create_session(scope, "scale_trial", now: now)
      assert_received {:checkout_params, trial_params}
      assert get_in(trial_params, ["subscription_data", "trial_period_days"]) == "14"
      assert is_nil(get_in(trial_params, ["subscription_data", "billing_cycle_anchor"]))
    end
  end

  describe "UsageReporter delta flushing" do
    test "reports committed current deltas (never reserved), advances watermark, and skips unchanged",
         %{account: account} do
      {_customer, _sub} = insert_metered_subscription(account)
      period = ~U[2026-12-01 00:00:00.000000Z]
      reset = ~U[2027-01-01 00:00:00.000000Z]
      now = ~U[2026-12-15 12:00:00Z]

      test_pid = self()

      Req.Test.expect(GoodBase.Payments.Stripe, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(test_pid, {:meter_req, conn.request_path, Jason.decode!(body), conn.req_headers})
        Req.Test.json(conn, %{"identifier" => "ok"})
      end)

      usage_fun_1 = fn acct_id, "exports", ^now ->
        assert acct_id == account.id
        {:ok, %{current: 150, reserved: 40, period: period, reset: reset}}
      end

      assert {:ok, %{accounts: 1, reported: 1, skipped: 0, errors: 0}} =
               UsageReportJob.run(now: now, lock: false, usage_status_fun: usage_fun_1)

      assert_received {:meter_req, "/v2/billing/meter_events", payload, headers}
      assert payload["event_name"] == "exports_overage"
      assert payload["payload"] == %{"stripe_customer_id" => "cus_meter_1", "value" => "150"}
      assert payload["identifier"] == "#{account.id}:exports:2026-12-01T00:00:00.000000Z:150"
      assert List.keyfind(headers, "stripe-version", 0) != nil

      report =
        Repo.get_by!(UsageReport, account_id: account.id, usage_key: "exports", period: period)

      assert report.reported_units == 150

      # Unchanged current skips without hitting Stripe.
      assert {:ok, %{reported: 0, skipped: 1, errors: 0}} =
               UsageReporter.flush_account(account.id,
                 now: now,
                 lock: false,
                 usage_status_fun: usage_fun_1
               )

      # Subsequent committed growth reports only the delta (225 - 150 = 75).
      Req.Test.expect(GoodBase.Payments.Stripe, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(test_pid, {:meter_delta_req, Jason.decode!(body)})
        Req.Test.json(conn, %{"identifier" => "ok"})
      end)

      usage_fun_2 = fn _id, "exports", ^now ->
        {:ok, %{current: 225, reserved: 10, period: period, reset: reset}}
      end

      assert {:ok, %{reported: 1, skipped: 0, errors: 0}} =
               UsageReporter.flush_account(account.id,
                 now: now,
                 lock: false,
                 usage_status_fun: usage_fun_2
               )

      assert_received {:meter_delta_req, delta_payload}
      assert delta_payload["payload"]["value"] == "75"
      assert Repo.reload!(report).reported_units == 225
    end

    test "treats 400 duplicate_meter_event as idempotent success and retries 409 transiently", %{
      account: account
    } do
      {_customer, _sub} = insert_metered_subscription(account)
      period = ~U[2026-12-01 00:00:00.000000Z]
      reset = ~U[2027-01-01 00:00:00.000000Z]
      now = ~U[2026-12-20 08:00:00Z]

      usage_fun = fn _id, "exports", ^now ->
        {:ok, %{current: 50, reserved: 0, period: period, reset: reset}}
      end

      # 409 concurrent conflict halts with error and leaves watermark untouched.
      Req.Test.expect(GoodBase.Payments.Stripe, fn conn ->
        conn
        |> Plug.Conn.put_status(409)
        |> Req.Test.json(%{
          "error" => %{
            "type" => "idempotency_error",
            "code" => "too_many_concurrent_requests",
            "message" => "Concurrent request"
          }
        })
      end)

      assert {:error, %{status: 409}} =
               UsageReporter.flush_account(account.id,
                 now: now,
                 lock: false,
                 usage_status_fun: usage_fun
               )

      assert Repo.get_by(UsageReport,
               account_id: account.id,
               usage_key: "exports",
               period: period
             ) ==
               nil

      # 400 duplicate_meter_event succeeds idempotently and advances watermark.
      Req.Test.expect(GoodBase.Payments.Stripe, fn conn ->
        conn
        |> Plug.Conn.put_status(400)
        |> Req.Test.json(%{
          "error" => %{
            "type" => "invalid_request_error",
            "code" => "duplicate_meter_event",
            "message" => "Event identifier has already been received"
          }
        })
      end)

      assert {:ok, %{reported: 1, skipped: 0, errors: 0}} =
               UsageReporter.flush_account(account.id,
                 now: now,
                 lock: false,
                 usage_status_fun: usage_fun
               )

      report =
        Repo.get_by!(UsageReport, account_id: account.id, usage_key: "exports", period: period)

      assert report.reported_units == 50
    end

    test "v1.invoice.created draft webhook triggers a final pre-finalization usage flush", %{
      account: account
    } do
      {_customer, _sub} = insert_metered_subscription(account)
      period = ~U[2026-12-01 00:00:00.000000Z]
      reset = ~U[2027-01-01 00:00:00.000000Z]
      now = ~U[2026-12-31 23:30:00Z]

      usage_fun = fn _id, "exports", ^now ->
        {:ok, %{current: 90, reserved: 0, period: period, reset: reset}}
      end

      Req.Test.stub(GoodBase.Payments.Stripe, fn conn ->
        case {conn.method, conn.request_path} do
          {"GET", "/v1/invoices/in_draft_flush_1"} ->
            Req.Test.json(conn, %{
              "id" => "in_draft_flush_1",
              "customer" => "cus_meter_1",
              "subscription" => "sub_meter_1",
              "livemode" => false,
              "status" => "draft",
              "currency" => "usd",
              "amount_due" => 9900,
              "amount_paid" => 0
            })

          {"POST", "/v2/billing/meter_events"} ->
            Req.Test.json(conn, %{"identifier" => "ok"})
        end
      end)

      payload = %{
        "id" => "evt_inv_draft_1",
        "type" => "v1.invoice.created",
        "livemode" => false,
        "related_object" => %{
          "id" => "in_draft_flush_1",
          "url" => "/v1/invoices/in_draft_flush_1"
        }
      }

      assert :ok =
               Invoice.handle(payload, now: now, lock: false, usage_status_fun: usage_fun)

      report =
        Repo.get_by!(UsageReport, account_id: account.id, usage_key: "exports", period: period)

      assert report.reported_units == 90
    end
  end

  describe "Stripe meter error thin events" do
    test "fetches complete v2 event and emits meter error telemetry" do
      test_pid = self()
      handler_id = "meter-error-test-#{System.unique_integer([:positive])}"

      :telemetry.attach(
        handler_id,
        [:goodbase_payments, :meter, :error],
        fn _event, measurements, metadata, _cfg ->
          send(test_pid, {:meter_telemetry, measurements, metadata})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      Req.Test.expect(GoodBase.Payments.Stripe, fn conn ->
        assert conn.method == "GET"
        assert conn.request_path == "/v2/core/events/evt_meter_err_1"

        Req.Test.json(conn, %{
          "id" => "evt_meter_err_1",
          "type" => "v1.billing.meter.error_report_triggered",
          "data" => %{
            "developer_message_summary" => "2 events failed validation",
            "reason" => %{
              "error_count" => 2,
              "error_types" => [
                %{"code" => "invalid_value", "error_count" => 2}
              ]
            }
          }
        })
      end)

      payload = %{
        "id" => "evt_meter_err_1",
        "type" => "v1.billing.meter.error_report_triggered",
        "livemode" => false,
        "related_object" => nil
      }

      assert :ok = Meter.handle(payload)
      assert_received {:meter_telemetry, %{error_count: 2}, metadata}
      assert metadata.event_id == "evt_meter_err_1"
      assert metadata.error_codes == ["invalid_value"]
    end
  end
end
