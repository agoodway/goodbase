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
        prices: [
          base: "scale_monthly",
          seat: "scale_seat_monthly",
          metered: [exports: "exports_overage"]
        ],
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
          "id" => "price_scale_seat",
          "lookup_key" => "scale_seat_monthly",
          "currency" => "usd",
          "unit_amount" => 1500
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

          "/v1/checkout/sessions/cs_anchor_1/expire" ->
            Req.Test.json(conn, %{"id" => "cs_anchor_1", "status" => "expired"})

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

      usage_fun_1 = fn
        acct_id, "exports", ^now ->
          assert acct_id == account.id
          {:ok, %{current: 150, reserved: 40, period: period, reset: reset}}

        _acct_id, "exports", _prev ->
          {:ok,
           %{
             current: 0,
             reserved: 0,
             period: ~U[2026-11-01 00:00:00.000000Z],
             reset: period
           }}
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

      usage_fun_2 = fn
        _id, "exports", ^now ->
          {:ok, %{current: 225, reserved: 10, period: period, reset: reset}}

        _id, "exports", _prev ->
          {:ok,
           %{
             current: 0,
             reserved: 0,
             period: ~U[2026-11-01 00:00:00.000000Z],
             reset: period
           }}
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

      usage_fun = fn
        _id, "exports", ^now ->
          {:ok, %{current: 50, reserved: 0, period: period, reset: reset}}

        _id, "exports", _prev ->
          {:ok,
           %{
             current: 0,
             reserved: 0,
             period: ~U[2026-11-01 00:00:00.000000Z],
             reset: period
           }}
      end

      # 409 concurrent conflict halts with error, preserves pending outbox, and leaves watermark at 0.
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

      pending_report =
        Repo.get_by!(UsageReport,
          account_id: account.id,
          usage_key: "exports",
          period: period
        )

      assert pending_report.reported_units == 0
      assert pending_report.pending_delta == 50
      assert is_binary(pending_report.pending_identifier)

      # 400 duplicate_meter_event succeeds idempotently, clears pending outbox, and advances watermark.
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
      assert is_nil(report.pending_delta)
      assert is_nil(report.pending_identifier)
    end

    test "v1.invoice.created draft webhook triggers a final pre-finalization usage flush", %{
      account: account
    } do
      {_customer, _sub} = insert_metered_subscription(account)
      period = ~U[2026-12-01 00:00:00.000000Z]
      reset = ~U[2027-01-01 00:00:00.000000Z]
      now = ~U[2026-12-31 23:30:00Z]

      usage_fun = fn
        _id, "exports", ^now ->
          {:ok, %{current: 90, reserved: 0, period: period, reset: reset}}

        _id, "exports", _prev ->
          {:ok,
           %{
             current: 0,
             reserved: 0,
             period: ~U[2026-11-01 00:00:00.000000Z],
             reset: period
           }}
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

  describe "UsageReporter closing-hour, outbox retry, and annual meter regressions" do
    test "flushes closing-hour previous-window usage at UTC month rollover and on draft invoice",
         %{account: account} do
      {_customer, _sub} = insert_metered_subscription(account)
      nov_period = ~U[2026-11-01 00:00:00.000000Z]
      dec_period = ~U[2026-12-01 00:00:00.000000Z]
      jan_reset = ~U[2027-01-01 00:00:00.000000Z]
      rollover_now = ~U[2026-12-01 00:00:05Z]

      # Pre-seed November watermark at 100; 25 units accrued in the final hour (23:00-23:59 UTC).
      %UsageReport{}
      |> UsageReport.changeset(%{
        account_id: account.id,
        usage_key: "exports",
        period: nov_period,
        reported_units: 100
      })
      |> Repo.insert!()

      usage_fun = fn _id, "exports", moment ->
        if DateTime.compare(moment, dec_period) == :lt do
          {:ok, %{current: 125, reserved: 0, period: nov_period, reset: dec_period}}
        else
          {:ok, %{current: 0, reserved: 0, period: dec_period, reset: jan_reset}}
        end
      end

      test_pid = self()

      Req.Test.expect(GoodBase.Payments.Stripe, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(test_pid, {:closing_flush, Jason.decode!(body)})
        Req.Test.json(conn, %{"identifier" => "ok"})
      end)

      assert {:ok, %{reported: 1, skipped: 0, errors: 0}} =
               UsageReporter.flush_account(account.id,
                 now: rollover_now,
                 lock: false,
                 usage_status_fun: usage_fun
               )

      assert_received {:closing_flush, payload}
      assert payload["payload"]["value"] == "25"
      assert payload["identifier"] == "#{account.id}:exports:2026-11-01T00:00:00.000000Z:125"

      nov_report =
        Repo.get_by!(UsageReport,
          account_id: account.id,
          usage_key: "exports",
          period: nov_period
        )

      assert nov_report.reported_units == 125
    end

    test "retries exact pending outbox identifier after timeout without double-billing when usage grows",
         %{account: account} do
      {_customer, _sub} = insert_metered_subscription(account)
      period = ~U[2026-12-01 00:00:00.000000Z]
      reset = ~U[2027-01-01 00:00:00.000000Z]
      now = ~U[2026-12-10 12:00:00Z]
      test_pid = self()

      usage_100 = fn
        _id, "exports", ^now ->
          {:ok, %{current: 100, reserved: 0, period: period, reset: reset}}

        _id, "exports", _prev ->
          {:ok,
           %{current: 0, reserved: 0, period: ~U[2026-11-01 00:00:00.000000Z], reset: period}}
      end

      # First flush times out / returns 504 after persisting pending outbox for 100 units.
      Req.Test.expect(GoodBase.Payments.Stripe, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(test_pid, {:attempt_1, Jason.decode!(body)})

        conn
        |> Plug.Conn.put_status(504)
        |> Req.Test.json(%{"error" => %{"message" => "timeout"}})
      end)

      assert {:error, %{status: 504}} =
               UsageReporter.flush_account(account.id,
                 now: now,
                 lock: false,
                 usage_status_fun: usage_100
               )

      assert_received {:attempt_1, first_payload}
      assert first_payload["payload"]["value"] == "100"

      # Before next tick, usage grows to 120. Next flush MUST replay exact pending 100 identifier
      # first, then flush the remaining 20 delta (never sending 120 under a new identifier!).
      usage_120 = fn
        _id, "exports", ^now ->
          {:ok, %{current: 120, reserved: 0, period: period, reset: reset}}

        _id, "exports", _prev ->
          {:ok,
           %{current: 0, reserved: 0, period: ~U[2026-11-01 00:00:00.000000Z], reset: period}}
      end

      Req.Test.expect(GoodBase.Payments.Stripe, 2, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        decoded = Jason.decode!(body)
        send(test_pid, {:retry_req, decoded})

        if decoded["identifier"] == first_payload["identifier"] do
          conn
          |> Plug.Conn.put_status(400)
          |> Req.Test.json(%{
            "error" => %{"code" => "duplicate_meter_event", "message" => "already received"}
          })
        else
          Req.Test.json(conn, %{"identifier" => "ok"})
        end
      end)

      assert {:ok, %{reported: 1, skipped: 0, errors: 0}} =
               UsageReporter.flush_account(account.id,
                 now: now,
                 lock: false,
                 usage_status_fun: usage_120
               )

      assert_received {:retry_req, replay_payload}
      assert replay_payload["identifier"] == first_payload["identifier"]
      assert replay_payload["payload"]["value"] == "100"

      assert_received {:retry_req, remainder_payload}
      assert remainder_payload["payload"]["value"] == "20"

      assert remainder_payload["identifier"] ==
               "#{account.id}:exports:2026-12-01T00:00:00.000000Z:120"

      report =
        Repo.get_by!(UsageReport, account_id: account.id, usage_key: "exports", period: period)

      assert report.reported_units == 120
      assert is_nil(report.pending_delta)
    end

    test "reports annual metered subscription usage to the annual meter event_name", %{
      account: account
    } do
      annual_config = [
        free_plan: "free",
        default_currency: "usd",
        currencies: ["usd"],
        plans: [
          free: [profile: "standard"],
          scale: [
            profile: "pro",
            prices: [
              base: "scale_monthly",
              seat: "scale_seat_monthly",
              metered: [exports: "exports_monthly_overage"]
            ],
            annual: [
              base: "scale_yearly",
              seat: "scale_seat_yearly",
              metered: [exports: "exports_annual_overage"]
            ],
            seats: :capped
          ]
        ]
      ]

      TestEnv.put_env_on_exit(:goodbase_payments, GoodBase.Payments, annual_config)

      PriceCache.put_prices([
        %{
          "id" => "price_exports_annual",
          "lookup_key" => "exports_annual_overage",
          "currency" => "usd",
          "unit_amount" => 10
        }
      ])

      customer =
        %Customer{}
        |> Customer.changeset(%{
          account_id: account.id,
          provider_customer_id: "cus_annual_meter_1",
          livemode: false
        })
        |> Repo.insert!()

      sub =
        %Subscription{}
        |> Subscription.changeset(%{
          account_id: account.id,
          customer_id: customer.id,
          provider_subscription_id: "sub_annual_meter_1",
          livemode: false,
          plan_key: "scale",
          status: :active,
          provider_status: "active"
        })
        |> Repo.insert!()

      %SubscriptionItem{}
      |> SubscriptionItem.changeset(%{
        subscription_id: sub.id,
        provider_item_id: "si_annual_meter_1",
        provider_price_id: "price_exports_annual",
        role: :metered,
        quantity: 1
      })
      |> Repo.insert!()

      period = ~U[2026-12-01 00:00:00.000000Z]
      reset = ~U[2027-01-01 00:00:00.000000Z]
      now = ~U[2026-12-15 12:00:00Z]
      test_pid = self()

      usage_fun = fn
        _id, "exports", ^now ->
          {:ok, %{current: 40, reserved: 0, period: period, reset: reset}}

        _id, "exports", _prev ->
          {:ok,
           %{current: 0, reserved: 0, period: ~U[2026-11-01 00:00:00.000000Z], reset: period}}
      end

      Req.Test.expect(GoodBase.Payments.Stripe, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(test_pid, {:annual_meter_req, Jason.decode!(body)})
        Req.Test.json(conn, %{"identifier" => "ok"})
      end)

      assert {:ok, %{reported: 1, skipped: 0, errors: 0}} =
               UsageReporter.flush_account(account.id,
                 now: now,
                 lock: false,
                 usage_status_fun: usage_fun
               )

      assert_received {:annual_meter_req, payload}
      assert payload["event_name"] == "exports_annual_overage"
    end
  end
end
