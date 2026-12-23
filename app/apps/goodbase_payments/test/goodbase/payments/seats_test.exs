defmodule GoodBase.Payments.SeatsTest do
  use GoodBase.DataCase, async: false

  import GoodBase.AccountsFixtures

  alias GoodBase.AccountProfiles.{Command, Store}
  alias GoodBase.AccountProfilesFixtures
  alias GoodBase.{Accounts, Authorization, Hooks, Repo, TestEnv}
  alias GoodBase.Accounts.Scope
  alias GoodBase.Hooks.{Event, Target}

  alias GoodBase.Payments.{
    Customer,
    Lifecycle,
    PriceCache,
    Seats,
    SeatSyncJob,
    Subscription,
    SubscriptionItem,
    Sync
  }

  alias Plug.Conn.Query

  @catalog_config [
    free_plan: "free",
    default_currency: "usd",
    currencies: ["usd"],
    plans: [
      free: [profile: "standard"],
      team_capped: [
        profile: "pro",
        prices: [base: "team_monthly", seat: "team_seat_monthly"],
        seats: :capped
      ],
      team_auto: [
        profile: "pro",
        prices: [base: "auto_monthly", seat: "auto_seat_monthly"],
        seats: :auto,
        proration_behavior: "always_invoice"
      ]
    ]
  ]

  setup do
    TestEnv.put_env_on_exit(:goodbase_payments, GoodBase.Payments, @catalog_config)

    previous_hooks = Hooks.runtime()
    on_exit(fn -> :persistent_term.put(Hooks, previous_hooks) end)
    TestEnv.put_env_on_exit(:goodbase, :extra_hook_providers, payments: Lifecycle)
    TestEnv.put_env_on_exit(:goodbase, Hooks, delivery: {Hooks.DeliveryAdapter, []})
    Hooks.validate!()

    owner = user_fixture()
    {:ok, account} = Accounts.create_account_with_owner(%{name: "Seat Org"}, owner)
    {:ok, scope} = Authorization.load_scope(Scope.for_user(owner), account)
    member_role = Enum.find(Authorization.list_roles(scope), &(&1.template_key == "member"))

    %{owner: owner, account: account, scope: scope, member_role: member_role}
  end

  defp insert_seat_subscription(account, plan_key, seat_quantity, opts \\ []) do
    customer =
      %Customer{}
      |> Customer.changeset(%{
        account_id: account.id,
        provider_customer_id:
          Keyword.get(opts, :cus_id, "cus_seat_#{System.unique_integer([:positive])}"),
        livemode: false
      })
      |> Repo.insert!()

    sub =
      %Subscription{}
      |> Subscription.changeset(%{
        account_id: account.id,
        customer_id: customer.id,
        provider_subscription_id:
          Keyword.get(opts, :sub_id, "sub_seat_#{System.unique_integer([:positive])}"),
        livemode: false,
        plan_key: plan_key,
        status: :active,
        provider_status: "active"
      })
      |> Repo.insert!()

    seat_item =
      %SubscriptionItem{}
      |> SubscriptionItem.changeset(%{
        subscription_id: sub.id,
        provider_item_id:
          Keyword.get(opts, :item_id, "si_seat_#{System.unique_integer([:positive])}"),
        provider_price_id: "price_seat_1",
        role: :seat,
        quantity: seat_quantity
      })
      |> Repo.insert!()

    {customer, sub, seat_item}
  end

  describe "capped seat enforcement on invite and unlock" do
    test "enforces purchased seat cap on invite and member unlock while ignoring service accounts",
         %{account: account, scope: scope, member_role: member_role} do
      {_customer, _sub, _item} = insert_seat_subscription(account, "team_capped", 2)

      # Service accounts must not consume a human seat.
      _service_account = service_account_fixture(account, name: "CI Bot")
      assert Seats.count_active_seats(account.id) == 1
      assert :ok == Seats.check_seat_capacity(account.id)

      # Second human member fits within purchased quantity 2.
      {:ok, second} =
        Accounts.invite_user_to_account(scope, "second@example.com", [member_role.id])

      assert Seats.count_active_seats(account.id) == 2

      # Third human member is blocked by accounts.member.invite check.
      assert {:error, :seat_limit_reached} =
               Accounts.invite_user_to_account(scope, "third@example.com", [member_role.id])

      # Locking second member frees one seat, allowing a replacement invite.
      {:ok, locked_second} = Accounts.lock_account_member(scope, second.id)
      assert Seats.count_active_seats(account.id) == 1

      {:ok, _replacement} =
        Accounts.invite_user_to_account(scope, "replacement@example.com", [member_role.id])

      assert Seats.count_active_seats(account.id) == 2

      # Unlocking the locked member now exceeds the 2-seat cap and is vetoed by accounts.member.unlock.
      assert {:error, :seat_limit_reached} =
               Accounts.unlock_account_member(scope, locked_second.id)
    end

    test "allows inviting beyond current quantity on seats: :auto plans", %{
      account: account,
      scope: scope,
      member_role: member_role
    } do
      {_customer, _sub, _item} = insert_seat_subscription(account, "team_auto", 1)

      assert {:ok, _member} =
               Accounts.invite_user_to_account(scope, "auto-member@example.com", [member_role.id])

      assert Seats.count_active_seats(account.id) == 2
    end
  end

  describe "auto seat synchronization" do
    test "updates Stripe subscription item with idempotency key and proration behavior", %{
      account: account,
      scope: scope,
      member_role: member_role
    } do
      {_customer, sub, seat_item} =
        insert_seat_subscription(account, "team_auto", 1,
          sub_id: "sub_auto_sync_1",
          item_id: "si_auto_sync_1"
        )

      {:ok, _member} =
        Accounts.invite_user_to_account(scope, "sync2@example.com", [member_role.id])

      test_pid = self()

      Req.Test.expect(GoodBase.Payments.Stripe, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)

        send(
          test_pid,
          {:stripe_seat_req, conn.method, conn.request_path, conn.req_headers, Query.decode(body)}
        )

        Req.Test.json(conn, %{"id" => seat_item.provider_item_id, "quantity" => 2})
      end)

      assert {:ok, %{quantity: 2, item: updated}} = SeatSyncJob.run(account.id, lock: false)
      assert updated.quantity == 2
      assert Repo.reload!(seat_item).quantity == 2

      assert_received {:stripe_seat_req, "POST", "/v1/subscription_items/si_auto_sync_1", headers,
                       params}

      assert params["quantity"] == "2"
      assert params["proration_behavior"] == "always_invoice"

      assert {"idempotency-key", idem_key} = List.keyfind(headers, "idempotency-key", 0)

      assert String.starts_with?(
               idem_key,
               "seat:#{account.id}:#{sub.provider_subscription_id}:1-to-2:"
             )

      # Second run when count already matches makes zero Stripe HTTP requests.
      assert {:ok, :unchanged} = Seats.sync_account(account.id, lock: false)
    end

    test "returns :noop on capped plans and enqueues from durable member observer", %{
      account: account
    } do
      {_customer, _sub, _item} = insert_seat_subscription(account, "team_capped", 5)
      assert {:ok, :noop} = Seats.sync_account(account.id, lock: false)

      test_pid = self()

      TestEnv.put_env_on_exit(:goodbase_payments, :seat_sync_enqueue_fun, fn acct_id ->
        send(test_pid, {:enqueued_seat_sync, acct_id})
        :ok
      end)

      event = %Event{
        id: Ecto.UUID.generate(),
        key: "accounts.member.invited",
        version: 1,
        account_id: account.id,
        occurred_at: DateTime.utc_now(),
        data: %{}
      }

      assert :ok =
               Seats.handle(event, %Target{
                 owner: :host,
                 handler_id: "payments.seat_sync.invited",
                 mode: :durable
               })

      assert_received {:enqueued_seat_sync, acct_id}
      assert acct_id == account.id
    end

    test "uses distinct transition idempotency keys when seat count oscillates within 24h", %{
      account: account,
      scope: scope
    } do
      {_customer, _sub, seat_item} = insert_seat_subscription(account, "team_auto", 1)
      member = user_fixture()
      au = account_user_fixture(member, account, :member)

      test_pid = self()

      Req.Test.stub(GoodBase.Payments.Stripe, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        params = Query.decode(body)
        {"idempotency-key", key} = List.keyfind(conn.req_headers, "idempotency-key", 0)
        send(test_pid, {:seat_key, params["quantity"], key})

        Req.Test.json(conn, %{
          "id" => seat_item.provider_item_id,
          "quantity" => String.to_integer(params["quantity"])
        })
      end)

      # 1 -> 2
      assert {:ok, _} = Seats.sync_account(account.id, lock: false)
      assert_received {:seat_key, "2", key_1_to_2}

      # Lock member: 2 -> 1
      {:ok, _} = Accounts.lock_account_member(scope, au.id)
      assert {:ok, _} = Seats.sync_account(account.id, lock: false)
      assert_received {:seat_key, "1", key_2_to_1}

      # Unlock member: 1 -> 2 again (must NOT reuse key_1_to_2!)
      Process.sleep(2)
      {:ok, _} = Accounts.unlock_account_member(scope, au.id)
      assert {:ok, _} = Seats.sync_account(account.id, lock: false)
      assert_received {:seat_key, "2", key_1_to_2_again}

      assert key_1_to_2 != key_2_to_1
      assert key_1_to_2 != key_1_to_2_again
      assert String.contains?(key_1_to_2, ":1-to-2:")
      assert String.contains?(key_2_to_1, ":2-to-1:")
      assert String.contains?(key_1_to_2_again, ":1-to-2:")
    end

    test "Sync.sync_subscription enqueues SeatSyncJob when active seats exceed mirrored :auto quantity",
         %{account: account} do
      member = user_fixture()
      _au = account_user_fixture(member, account, :member)

      PriceCache.put_prices([
        %{
          "id" => "price_auto_base",
          "lookup_key" => "auto_monthly",
          "currency" => "usd",
          "unit_amount" => 2900
        },
        %{
          "id" => "price_auto_seat",
          "lookup_key" => "auto_seat_monthly",
          "currency" => "usd",
          "unit_amount" => 1000
        }
      ])

      _ctx = AccountProfilesFixtures.install!()

      {:ok, _} =
        Store.change(%Command{
          action: "create",
          key: "pro",
          label: "Pro",
          values: %{}
        })

      customer =
        %Customer{}
        |> Customer.changeset(%{
          account_id: account.id,
          provider_customer_id: "cus_sync_seat_1",
          livemode: false
        })
        |> Repo.insert!()

      test_pid = self()

      TestEnv.put_env_on_exit(:goodbase_payments, :seat_sync_enqueue_fun, fn acct_id ->
        send(test_pid, {:reconcile_seat_sync, acct_id})
        :ok
      end)

      raw_sub = %{
        "id" => "sub_sync_seat_1",
        "customer" => customer.provider_customer_id,
        "livemode" => false,
        "status" => "active",
        "currency" => "usd",
        "items" => %{
          "data" => [
            %{"id" => "si_b", "price" => %{"id" => "price_auto_base"}, "quantity" => 1},
            %{"id" => "si_s", "price" => %{"id" => "price_auto_seat"}, "quantity" => 1}
          ]
        }
      }

      assert {:ok, _sub} = Sync.sync_subscription(raw_sub)
      assert_received {:reconcile_seat_sync, acct_id}
      assert acct_id == account.id
    end
  end
end
