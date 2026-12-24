defmodule GoodBase.Payments.Stripe.WebhooksAndSyncTest do
  use GoodBase.DataCase, async: false

  import GoodBase.AccountsFixtures

  alias GoodBase.{AccountProfiles, AccountProfilesFixtures, Accounts, TestEnv}
  alias GoodBase.AccountProfiles.{Assignment, Command, Store}
  alias GoodBase.Notifications.Notification
  alias GoodBase.Payments

  alias GoodBase.Payments.{
    Customer,
    Invoice,
    Notifications,
    PriceCache,
    Reconcile,
    Subscription,
    Sync
  }

  alias GoodBase.Payments.Stripe.{Signature, WebhookHandler}
  alias GoodBase.Webhooks.Inbound.{Endpoint, Event}
  alias Plug.Conn.Query

  @catalog_config [
    free_plan: "free",
    default_currency: "usd",
    currencies: ["usd", "eur"],
    plans: [
      free: [profile: "standard"],
      pro: [
        profile: "pro",
        prices: [base: "pro_monthly", seat: "pro_seat_monthly"]
      ]
    ],
    past_due_grace_days: 7
  ]

  setup do
    TestEnv.put_env_on_exit(:goodbase_payments, GoodBase.Payments, @catalog_config)
    _ctx = AccountProfilesFixtures.install!()

    {:ok, _pro} =
      Store.change(%Command{
        action: "create",
        key: "pro",
        label: "Pro",
        values: %{}
      })

    owner = user_fixture()
    {:ok, account} = Accounts.create_account_with_owner(%{name: "Webhook Org"}, owner)

    %{owner: owner, account: account}
  end

  describe "Signature.verify/4" do
    test "verifies v1 across rotated secrets, ignores v0 and unsigned debug fields, rejects stale timestamps" do
      body = ~s({"id":"evt_1","type":"v2.core.event_destination.ping"})
      now = 1_766_400_000
      old_secret = "whsec_old_secret"
      new_secret = "whsec_new_secret"

      sig_old = hmac_v1(now, body, old_secret)
      sig_new = hmac_v1(now, body, new_secret)

      # Multiple v1 values + v0 + unsigned debug keys
      header =
        "t=#{now},v0=deadbeef,v1=#{sig_old},secret=forged,destination=forged,payload=forged,unknown=1"

      conn = conn_with_sig(header)
      assert :ok = Signature.verify(conn, body, [new_secret, old_secret], now: now)

      # Only v0 or unsigned debug keys cannot pass
      forged_conn = conn_with_sig("t=#{now},v0=#{sig_new},secret=#{new_secret}")

      assert {:error, :invalid_signature} =
               Signature.verify(forged_conn, body, [new_secret], now: now)

      # Stale timestamp rejected
      stale_ts = now - 301
      stale_conn = conn_with_sig("t=#{stale_ts},v1=#{hmac_v1(stale_ts, body, new_secret)}")

      assert {:error, :stale_timestamp} =
               Signature.verify(stale_conn, body, [new_secret], now: now)

      # Missing header rejected
      assert {:error, :missing_signature} =
               Signature.verify(Plug.Test.conn(:post, "/"), body, [new_secret], now: now)

      # Zero tolerance is forbidden
      assert_raise ArgumentError, ~r/positive integer/, fn ->
        Signature.verify(conn, body, [new_secret], tolerance: 0, now: now)
      end
    end
  end

  describe "WebhookHandler dispatch and transactional sync" do
    test "handles ping, livemode mismatch, and invalid related_object.url" do
      assert %{external_id: "evt_ping", event_type: "v2.core.event_destination.ping"} =
               WebhookHandler.extract_metadata(Plug.Test.conn(:post, "/"), %{
                 "id" => "evt_ping",
                 "type" => "v2.core.event_destination.ping"
               })

      assert :ok =
               WebhookHandler.handle_event(
                 %{
                   payload: %{
                     "id" => "evt_ping",
                     "type" => "v2.core.event_destination.ping",
                     "livemode" => false
                   }
                 },
                 lock: false
               )

      assert {:error, :permanent, :livemode_mismatch} =
               WebhookHandler.handle_event(
                 %{
                   payload: %{
                     "id" => "evt_live",
                     "type" => "v2.core.event_destination.ping",
                     "livemode" => true
                   }
                 },
                 lock: false
               )

      assert {:error, :permanent, :invalid_related_object_url} =
               WebhookHandler.handle_event(
                 %{
                   payload: %{
                     "id" => "evt_bad",
                     "type" => "v1.customer.subscription.updated",
                     "livemode" => false,
                     "related_object" => %{
                       "id" => "sub_1",
                       "url" => "https://evil.test/v1/subscriptions/sub_1"
                     }
                   }
                 },
                 lock: false
               )
    end

    test "syncs subscription items, assigns profile atomically, and replays idempotently", %{
      account: account
    } do
      period_start = 1_766_000_000
      period_end = 1_768_592_000

      raw_sub = %{
        "id" => "sub_wh_1",
        "livemode" => false,
        "status" => "active",
        "cancel_at_period_end" => false,
        "currency" => "eur",
        "presentment_details" => %{"presentment_currency" => "usd"},
        "customer" => %{
          "id" => "cus_wh_1",
          "livemode" => false,
          "email" => "owner@example.com",
          "currency" => "eur",
          "metadata" => %{"account_id" => account.id}
        },
        "items" => %{
          "data" => [
            %{
              "id" => "si_base_1",
              "quantity" => 1,
              "current_period_start" => period_start,
              "current_period_end" => period_end,
              "price" => %{"id" => "price_pro_base", "lookup_key" => "pro_monthly"}
            },
            %{
              "id" => "si_seat_1",
              "quantity" => 4,
              "current_period_start" => period_start,
              "current_period_end" => period_end,
              "price" => %{"id" => "price_pro_seat", "lookup_key" => "pro_seat_monthly"}
            }
          ]
        }
      }

      event = %{
        payload: %{
          "id" => "evt_sub_1",
          "type" => "v1.customer.subscription.updated",
          "livemode" => false,
          "related_object" => %{"id" => "sub_wh_1", "url" => "/v1/subscriptions/sub_wh_1"}
        }
      }

      Req.Test.expect(GoodBase.Payments.Stripe, 2, fn conn ->
        assert conn.request_path == "/v1/subscriptions/sub_wh_1"
        Req.Test.json(conn, raw_sub)
      end)

      assert :ok = WebhookHandler.handle_event(event, lock: false)

      sub = Payments.live_subscription(account.id)
      assert sub.status == :active
      assert sub.plan_key == "pro"
      assert sub.currency == "eur"
      assert sub.presentment_currency == "usd"
      assert length(sub.items) == 2
      assert Enum.find(sub.items, &(&1.role == :seat)).quantity == 4
      assert DateTime.compare(sub.current_period_end, DateTime.from_unix!(period_end)) == :eq

      assignment = Repo.get!(Assignment, account.id)
      assert AccountProfiles.Store.profile(account.id).key == "pro"
      first_updated_at = assignment.updated_at

      # Exact replay leaves profile assignment untouched (no-op).
      assert :ok = WebhookHandler.handle_event(event, lock: false)
      assert Repo.get!(Assignment, account.id).updated_at == first_updated_at
    end

    test "rolls back subscription upsert when target profile does not exist", %{account: account} do
      bad_config = [
        default_currency: "usd",
        currencies: ["usd"],
        plans: [ghost: [profile: "nonexistent_profile", prices: [base: "ghost_monthly"]]]
      ]

      Req.Test.expect(GoodBase.Payments.Stripe, fn conn ->
        Req.Test.json(conn, %{
          "id" => "sub_rollback_1",
          "livemode" => false,
          "status" => "active",
          "customer" => %{
            "id" => "cus_rb_1",
            "livemode" => false,
            "metadata" => %{"account_id" => account.id}
          },
          "items" => %{
            "data" => [
              %{
                "id" => "si_rb_1",
                "quantity" => 1,
                "price" => %{"id" => "price_ghost", "lookup_key" => "ghost_monthly"}
              }
            ]
          }
        })
      end)

      event = %{
        payload: %{
          "id" => "evt_rb_1",
          "type" => "v1.customer.subscription.created",
          "livemode" => false,
          "related_object" => %{
            "id" => "sub_rollback_1",
            "url" => "/v1/subscriptions/sub_rollback_1"
          }
        }
      }

      assert {:error, :permanent, {:profile_assignment_failed, "nonexistent_profile", :not_found}} =
               WebhookHandler.handle_event(event, lock: false, config: bad_config)

      assert is_nil(Repo.get_by(Subscription, provider_subscription_id: "sub_rollback_1"))
    end

    test "guards trial_will_end notifications, mirrors failed invoices, and handles customer deletion",
         %{account: account, owner: owner} do
      customer =
        %Customer{}
        |> Customer.changeset(%{
          account_id: account.id,
          provider_customer_id: "cus_notifs_1",
          livemode: false
        })
        |> Repo.insert!()

      future_trial_end =
        DateTime.utc_now() |> DateTime.add(3 * 86_400, :second) |> DateTime.to_unix()

      Req.Test.expect(GoodBase.Payments.Stripe, 4, fn conn ->
        case conn.request_path do
          "/v1/subscriptions/sub_trial_active" ->
            # Trial already converted to active — should NOT notify trial_ending.
            Req.Test.json(conn, %{
              "id" => "sub_trial_active",
              "customer" => customer.provider_customer_id,
              "livemode" => false,
              "status" => "active",
              "trial_end" => future_trial_end,
              "items" => %{
                "data" => [
                  %{"id" => "si_t1", "price" => %{"id" => "p1", "lookup_key" => "pro_monthly"}}
                ]
              }
            })

          "/v1/subscriptions/sub_trial_live" ->
            Req.Test.json(conn, %{
              "id" => "sub_trial_live",
              "customer" => customer.provider_customer_id,
              "livemode" => false,
              "status" => "trialing",
              "trial_end" => future_trial_end,
              "items" => %{
                "data" => [
                  %{"id" => "si_t2", "price" => %{"id" => "p2", "lookup_key" => "pro_monthly"}}
                ]
              }
            })

          "/v1/invoices/in_fail_1" ->
            Req.Test.json(conn, %{
              "id" => "in_fail_1",
              "customer" => customer.provider_customer_id,
              "livemode" => false,
              "status" => "open",
              "currency" => "eur",
              "amount_due" => 2700,
              "amount_paid" => 0,
              "attempt_count" => 1,
              "hosted_invoice_url" => "https://invoice.stripe.com/i/fail_1",
              "presentment_details" => %{
                "presentment_currency" => "usd",
                "presentment_amount" => 2950
              }
            })

          "/v1/customers/cus_notifs_1" ->
            Req.Test.json(conn, %{"id" => "cus_notifs_1", "deleted" => true})
        end
      end)

      assert :ok =
               WebhookHandler.handle_event(
                 %{
                   payload: %{
                     "id" => "evt_t1",
                     "type" => "v1.customer.subscription.trial_will_end",
                     "livemode" => false,
                     "related_object" => %{
                       "id" => "sub_trial_active",
                       "url" => "/v1/subscriptions/sub_trial_active"
                     }
                   }
                 },
                 lock: false
               )

      refute Repo.exists?(
               from n in Notification,
                 where: n.account_id == ^account.id and n.kind == "payments:trial_ending"
             )

      # End the first live sub before testing the trialing sub
      Repo.get_by!(Subscription, provider_subscription_id: "sub_trial_active")
      |> Subscription.changeset(%{status: :ended, provider_status: "canceled"})
      |> Repo.update!()

      assert :ok =
               WebhookHandler.handle_event(
                 %{
                   payload: %{
                     "id" => "evt_t2",
                     "type" => "v1.customer.subscription.trial_will_end",
                     "livemode" => false,
                     "related_object" => %{
                       "id" => "sub_trial_live",
                       "url" => "/v1/subscriptions/sub_trial_live"
                     }
                   }
                 },
                 lock: false
               )

      assert Repo.exists?(
               from n in Notification,
                 where:
                   n.account_id == ^account.id and n.user_id == ^owner.id and
                     n.kind == "payments:trial_ending"
             )

      assert :ok =
               WebhookHandler.handle_event(
                 %{
                   payload: %{
                     "id" => "evt_inv_fail",
                     "type" => "v1.invoice.payment_failed",
                     "livemode" => false,
                     "related_object" => %{"id" => "in_fail_1", "url" => "/v1/invoices/in_fail_1"}
                   }
                 },
                 lock: false
               )

      inv = Repo.get_by!(Invoice, provider_invoice_id: "in_fail_1")
      assert inv.presentment_currency == "usd"
      assert inv.presentment_amount == 2950

      assert Repo.exists?(
               from n in Notification,
                 where:
                   n.account_id == ^account.id and n.user_id == ^owner.id and
                     n.kind == "payments:payment_failed"
             )

      assert :ok =
               WebhookHandler.handle_event(
                 %{
                   payload: %{
                     "id" => "evt_cus_del",
                     "type" => "v1.customer.deleted",
                     "livemode" => false,
                     "related_object" => %{
                       "id" => "cus_notifs_1",
                       "url" => "/v1/customers/cus_notifs_1"
                     }
                   }
                 },
                 lock: false
               )

      assert Repo.reload!(customer).deleted_at != nil
    end
  end

  describe "Reconcile.run/1" do
    test "follows next_page_url and skips already-seen inbound events", %{account: account} do
      endpoint =
        %Endpoint{}
        |> Ecto.Changeset.change(%{
          id: Ecto.UUID.generate(),
          name: "Stripe",
          handler: "stripe",
          token: "tok_#{System.unique_integer([:positive])}",
          auth_type: :custom,
          auth_config: %{},
          secret: "whsec_test_123"
        })
        |> Repo.insert!()

      %Event{}
      |> Ecto.Changeset.change(%{
        id: Ecto.UUID.generate(),
        endpoint_id: endpoint.id,
        handler: "stripe",
        external_id: "evt_seen_1",
        event_type: "v1.customer.updated",
        status: :processed,
        raw_body: "{}",
        received_at: DateTime.utc_now()
      })
      |> Repo.insert!()

      Req.Test.expect(GoodBase.Payments.Stripe, 3, fn conn ->
        case {conn.request_path, conn.query_string} do
          {"/v2/core/events", "page=p2"} ->
            Req.Test.json(conn, %{
              "data" => [
                %{
                  "id" => "evt_unseen_2",
                  "type" => "v1.customer.updated",
                  "livemode" => false,
                  "related_object" => %{"id" => "cus_rec_2", "url" => "/v1/customers/cus_rec_2"}
                }
              ],
              "next_page_url" => nil
            })

          {"/v2/core/events", _} ->
            Req.Test.json(conn, %{
              "data" => [
                %{
                  "id" => "evt_seen_1",
                  "type" => "v1.customer.updated",
                  "livemode" => false,
                  "related_object" => %{"id" => "cus_seen", "url" => "/v1/customers/cus_seen"}
                }
              ],
              "next_page_url" => "/v2/core/events?page=p2"
            })

          {"/v1/customers/cus_rec_2", _} ->
            Req.Test.json(conn, %{
              "id" => "cus_rec_2",
              "livemode" => false,
              "email" => "reconciled@example.com",
              "metadata" => %{"account_id" => account.id}
            })
        end
      end)

      assert {:ok, %{processed: 1, skipped: 1, errors: 0}} =
               Reconcile.run(types: ["v1.customer.updated"], lock: false)

      assert Payments.customer_for_account(account.id).provider_customer_id == "cus_rec_2"
    end

    test "Signature.verify rejects fresh mismatched v1 digest and tampered raw body" do
      secret = "whsec_verify_regression_secret"
      now = ~U[2026-12-28 12:00:00Z]
      ts = DateTime.to_unix(now)
      raw_body = ~s({"id":"evt_sig_1","type":"v1.customer.updated"})

      valid_sig =
        :crypto.mac(:hmac, :sha256, secret, "#{ts}.#{raw_body}")
        |> Base.encode16(case: :lower)

      bad_sig = String.duplicate("a", 64)

      assert :ok =
               Signature.verify(
                 conn_with_sig("t=#{ts},v1=#{valid_sig}"),
                 raw_body,
                 [secret],
                 now: ts
               )

      assert {:error, :invalid_signature} =
               Signature.verify(
                 conn_with_sig("t=#{ts},v1=#{bad_sig}"),
                 raw_body,
                 [secret],
                 now: ts
               )

      assert {:error, :invalid_signature} =
               Signature.verify(
                 conn_with_sig("t=#{ts},v1=#{valid_sig}"),
                 ~s({"id":"evt_sig_1","type":"v1.customer.deleted"}),
                 [secret],
                 now: ts
               )
    end

    test "Sync handles canceled, paused, unpaid downgrades, past_due anchor preservation, and live-sub precedence",
         %{account: account} do
      PriceCache.put_prices([
        %{
          "id" => "price_pro_base",
          "lookup_key" => "pro_monthly",
          "currency" => "usd",
          "unit_amount" => 4900
        }
      ])

      customer =
        %Customer{}
        |> Customer.changeset(%{
          account_id: account.id,
          provider_customer_id: "cus_trans_1",
          livemode: false
        })
        |> Repo.insert!()

      sub_payload = fn id, status ->
        %{
          "id" => id,
          "customer" => customer.provider_customer_id,
          "livemode" => false,
          "status" => status,
          "currency" => "usd",
          "items" => %{
            "data" => [
              %{"id" => "si_#{id}", "price" => %{"id" => "price_pro_base"}, "quantity" => 1}
            ]
          }
        }
      end

      t1 = ~U[2026-12-01 10:00:00Z]
      t2 = ~U[2026-12-02 10:00:00Z]
      t3 = ~U[2026-12-03 10:00:00Z]
      t_expired = ~U[2026-12-12 10:00:00Z]

      assigned_key = fn -> AccountProfiles.Store.profile(account.id).key end

      # Activate sub_1 -> profile "pro"
      assert {:ok, sub_1} =
               Sync.sync_subscription(sub_payload.("sub_t1", "active"), now: t1)

      assert assigned_key.() == "pro"

      # Syncing an older canceled sub_0 does NOT downgrade account or emit subscription_ended!
      assert {:ok, _old} =
               Sync.sync_subscription(sub_payload.("sub_old_0", "canceled"),
                 now: t1
               )

      assert assigned_key.() == "pro"

      assert Repo.all(
               from n in Notification,
                 where: n.account_id == ^account.id and n.kind == "payments:subscription_ended"
             ) == []

      # Transition sub_1 to past_due -> sets past_due_since once and preserves across repeated syncs
      assert {:ok, pd_1} =
               Sync.sync_subscription(sub_payload.("sub_t1", "past_due"),
                 now: t1
               )

      assert DateTime.compare(pd_1.past_due_since, t1) == :eq

      assert {:ok, pd_2} =
               Sync.sync_subscription(sub_payload.("sub_t1", "past_due"),
                 now: t2
               )

      assert DateTime.compare(pd_2.past_due_since, t1) == :eq

      # Sweep past_due after grace expiry downgrades AccountProfiles to "standard"
      assert {:ok, %{checked: 1, downgraded: 1}} =
               Sync.sweep_expired_past_due(now: t_expired, lock: false)

      assert assigned_key.() == "standard"

      # Recovery to active clears past_due_since and restores "pro"
      assert {:ok, rec} =
               Sync.sync_subscription(sub_payload.("sub_t1", "active"), now: t3)

      assert is_nil(rec.past_due_since)
      assert assigned_key.() == "pro"

      # Pause downgrades to "standard" without emitting ended notification
      assert {:ok, _} =
               Sync.sync_subscription(sub_payload.("sub_t1", "paused"), now: t3)

      assert assigned_key.() == "standard"

      # Cancel transitions to :ended, downgrades, and emits single payments:subscription_ended
      assert {:ok, _} =
               Sync.sync_subscription(sub_payload.("sub_t1", "active"), now: t3)

      assert {:ok, _} =
               Sync.sync_subscription(sub_payload.("sub_t1", "canceled"),
                 now: t3
               )

      assert assigned_key.() == "standard"

      ended_notifs =
        Repo.all(
          from n in Notification,
            where: n.account_id == ^account.id and n.kind == "payments:subscription_ended"
        )

      assert length(ended_notifs) == 1

      # Re-syncing already canceled subscription does NOT emit a duplicate notification
      assert {:ok, _} =
               Sync.sync_subscription(sub_payload.("sub_t1", "canceled"),
                 now: t3
               )

      assert length(
               Repo.all(
                 from n in Notification,
                   where: n.account_id == ^account.id and n.kind == "payments:subscription_ended"
               )
             ) == 1

      # Unpaid also downgrades to "standard"
      assert {:ok, _} =
               Sync.sync_subscription(sub_payload.("sub_t2", "active"), now: t3)

      assert {:ok, _} =
               Sync.sync_subscription(sub_payload.("sub_t2", "unpaid"), now: t3)

      assert assigned_key.() == "standard"
      assert sub_1.id != nil
    end

    test "resync_account sorts non-live subscriptions first to heal partial unique index conflict",
         %{account: account} do
      PriceCache.put_prices([
        %{
          "id" => "price_pro_base",
          "lookup_key" => "pro_monthly",
          "currency" => "usd",
          "unit_amount" => 4900
        }
      ])

      customer =
        %Customer{}
        |> Customer.changeset(%{
          account_id: account.id,
          provider_customer_id: "cus_heal_1",
          livemode: false
        })
        |> Repo.insert!()

      # Local DB still thinks sub_old is active (missed webhook).
      %Subscription{}
      |> Subscription.changeset(%{
        account_id: account.id,
        customer_id: customer.id,
        provider_subscription_id: "sub_old_stale",
        livemode: false,
        plan_key: "pro",
        status: :active,
        provider_status: "active"
      })
      |> Repo.insert!()

      # Stripe returns newest-first: [sub_new (active), sub_old_stale (canceled)]!
      Req.Test.stub(GoodBase.Payments.Stripe, fn conn ->
        case conn.request_path do
          "/v1/customers/cus_heal_1" ->
            Req.Test.json(conn, %{
              "id" => "cus_heal_1",
              "livemode" => false,
              "metadata" => %{"account_id" => account.id}
            })

          "/v1/subscriptions" ->
            Req.Test.json(conn, %{
              "data" => [
                %{
                  "id" => "sub_new_live",
                  "customer" => "cus_heal_1",
                  "livemode" => false,
                  "status" => "active",
                  "currency" => "usd",
                  "items" => %{
                    "data" => [
                      %{"id" => "si_new", "price" => %{"id" => "price_pro_base"}, "quantity" => 1}
                    ]
                  }
                },
                %{
                  "id" => "sub_old_stale",
                  "customer" => "cus_heal_1",
                  "livemode" => false,
                  "status" => "canceled",
                  "currency" => "usd",
                  "items" => %{
                    "data" => [
                      %{"id" => "si_old", "price" => %{"id" => "price_pro_base"}, "quantity" => 1}
                    ]
                  }
                }
              ]
            })

          "/v1/invoices" ->
            Req.Test.json(conn, %{"data" => []})
        end
      end)

      assert {:ok, _} = Sync.resync_account(account.id, lock: false)
      assert Payments.live_subscription(account.id).provider_subscription_id == "sub_new_live"

      assert Repo.get_by!(Subscription, provider_subscription_id: "sub_old_stale").status ==
               :ended
    end

    test "suppresses payments:payment_failed alert when refetched invoice is already paid", %{
      account: account
    } do
      customer =
        %Customer{}
        |> Customer.changeset(%{
          account_id: account.id,
          provider_customer_id: "cus_paid_inv_1",
          livemode: false
        })
        |> Repo.insert!()

      raw_paid = %{
        "id" => "in_already_paid_1",
        "customer" => customer.provider_customer_id,
        "livemode" => false,
        "status" => "paid",
        "paid" => true,
        "currency" => "usd",
        "amount_due" => 4900,
        "amount_paid" => 4900
      }

      assert {:ok, inv} =
               Sync.sync_invoice(raw_paid,
                 event_type: "v1.invoice.payment_failed"
               )

      assert inv.status == "paid"

      assert Repo.all(
               from n in Notification,
                 where: n.account_id == ^account.id and n.kind == "payments:payment_failed"
             ) == []
    end

    test "WebhookHandler classifies 4xx vs 5xx errors and handles customer.deleted 404 fallback",
         %{
           account: account
         } do
      customer =
        %Customer{}
        |> Customer.changeset(%{
          account_id: account.id,
          provider_customer_id: "cus_del_404",
          livemode: false
        })
        |> Repo.insert!()

      # Non-transient 400 -> permanent error tuple
      Req.Test.expect(GoodBase.Payments.Stripe, fn conn ->
        conn
        |> Plug.Conn.put_status(400)
        |> Req.Test.json(%{"error" => %{"message" => "bad req"}})
      end)

      assert {:error, :permanent, %{status: 400}} =
               WebhookHandler.handle_event(
                 %{
                   payload: %{
                     "id" => "evt_err_400",
                     "type" => "v1.customer.updated",
                     "livemode" => false,
                     "related_object" => %{"id" => "cus_err", "url" => "/v1/customers/cus_err"}
                   }
                 },
                 livemode: false,
                 lock: false
               )

      # Transient 503 -> retryable 2-tuple error
      Req.Test.expect(GoodBase.Payments.Stripe, fn conn ->
        conn |> Plug.Conn.put_status(503) |> Req.Test.json(%{"error" => %{"message" => "down"}})
      end)

      assert {:error, %{status: 503, transient?: true}} =
               WebhookHandler.handle_event(
                 %{
                   payload: %{
                     "id" => "evt_err_503",
                     "type" => "v1.customer.updated",
                     "livemode" => false,
                     "related_object" => %{"id" => "cus_err", "url" => "/v1/customers/cus_err"}
                   }
                 },
                 livemode: false,
                 lock: false
               )

      # customer.deleted receiving 404 still marks local customer deleted
      Req.Test.expect(GoodBase.Payments.Stripe, fn conn ->
        conn
        |> Plug.Conn.put_status(404)
        |> Req.Test.json(%{"error" => %{"code" => "resource_missing"}})
      end)

      assert :ok =
               WebhookHandler.handle_event(
                 %{
                   payload: %{
                     "id" => "evt_del_404",
                     "type" => "v1.customer.deleted",
                     "livemode" => false,
                     "related_object" => %{
                       "id" => "cus_del_404",
                       "url" => "/v1/customers/cus_del_404"
                     }
                   }
                 },
                 livemode: false,
                 lock: false
               )

      assert not is_nil(Repo.reload!(customer).deleted_at)
    end

    test "Reconcile chunks default >20 event types, isolates event errors, and replays failed inbound rows",
         %{account: account} do
      endpoint =
        %Endpoint{}
        |> Ecto.Changeset.change(%{
          id: Ecto.UUID.generate(),
          name: "Stripe Reconcile Chunk",
          handler: "stripe",
          auth_type: :custom,
          secret: "whsec_chunk_test",
          token: "tok_rec_chunk_#{System.unique_integer([:positive])}",
          enabled: true
        })
        |> Repo.insert!()

      # A :failed inbound event MUST be replayed (not treated as seen).
      %Event{}
      |> Ecto.Changeset.change(%{
        id: Ecto.UUID.generate(),
        endpoint_id: endpoint.id,
        handler: "stripe",
        external_id: "evt_failed_retry_1",
        event_type: "v1.customer.updated",
        status: :failed,
        raw_body: "{}",
        received_at: DateTime.utc_now()
      })
      |> Repo.insert!()

      test_pid = self()
      chunk_counter = start_supervised!({Agent, fn -> 0 end})

      Req.Test.stub(GoodBase.Payments.Stripe, fn conn ->
        case conn.request_path do
          "/v2/core/events" ->
            idx = Agent.get_and_update(chunk_counter, fn n -> {n + 1, n + 1} end)
            params = Query.decode(conn.query_string)
            types = Map.fetch!(params, "types")
            assert length(types) <= 20
            send(test_pid, {:reconcile_chunk, idx, length(types)})

            if idx == 1 do
              Req.Test.json(conn, %{
                "data" => [
                  %{
                    "id" => "evt_bad_1",
                    "type" => "v1.customer.updated",
                    "livemode" => false,
                    "related_object" => %{"id" => "cus_500", "url" => "/v1/customers/cus_500"}
                  },
                  %{
                    "id" => "evt_failed_retry_1",
                    "type" => "v1.customer.updated",
                    "livemode" => false,
                    "related_object" => %{
                      "id" => "cus_retry_ok",
                      "url" => "/v1/customers/cus_retry_ok"
                    }
                  }
                ],
                "next_page_url" => nil
              })
            else
              Req.Test.json(conn, %{"data" => [], "next_page_url" => nil})
            end

          "/v1/customers/cus_500" ->
            conn
            |> Plug.Conn.put_status(500)
            |> Req.Test.json(%{"error" => %{"message" => "boom"}})

          "/v1/customers/cus_retry_ok" ->
            Req.Test.json(conn, %{
              "id" => "cus_retry_ok",
              "livemode" => false,
              "metadata" => %{"account_id" => account.id}
            })
        end
      end)

      assert {:ok, %{processed: 1, skipped: 0, errors: 1}} = Reconcile.run(lock: false)
      assert_received {:reconcile_chunk, 1, 20}
      assert_received {:reconcile_chunk, 2, chunk_2_len}
      assert chunk_2_len > 0
      assert Payments.customer_for_account(account.id).provider_customer_id == "cus_retry_ok"
    end

    test "Notifications declares email_template on every kind and renders Liquid templates", %{
      account: account
    } do
      kinds = Notifications.kinds()
      assert length(kinds) == 4

      for kind <- kinds do
        assert kind.email_template == kind.name

        notification = %Notification{
          id: Ecto.UUID.generate(),
          account_id: account.id,
          kind: kind.name,
          params: %{
            "account_name" => account.name,
            "amount_due" => "$49.00",
            "plan_name" => "Pro",
            "balance" => 50,
            "threshold" => 100
          }
        }

        rendered =
          Notifications.render_email(notification, %{
            account: account,
            kind: kind
          })

        assert is_binary(rendered.subject) and rendered.subject != ""
        assert is_binary(rendered.text) and rendered.text != ""
      end
    end
  end

  defp conn_with_sig(header) do
    Plug.Test.conn(:post, "/webhooks/in/tok")
    |> Plug.Conn.put_req_header("stripe-signature", header)
  end

  defp hmac_v1(timestamp, raw_body, secret) do
    :crypto.mac(:hmac, :sha256, secret, "#{timestamp}.#{raw_body}")
    |> Base.encode16(case: :lower)
  end
end
