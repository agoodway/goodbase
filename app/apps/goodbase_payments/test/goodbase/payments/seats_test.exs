defmodule GoodBase.Payments.SeatsTest do
  use GoodBase.DataCase, async: false

  import GoodBase.AccountsFixtures

  alias GoodBase.{Accounts, Authorization, Hooks, Repo, TestEnv}
  alias GoodBase.Accounts.Scope
  alias GoodBase.Hooks.{Event, Target}

  alias GoodBase.Payments.{
    Customer,
    Lifecycle,
    Seats,
    SeatSyncJob,
    Subscription,
    SubscriptionItem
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

      assert List.keyfind(headers, "idempotency-key", 0) ==
               {"idempotency-key", "seat:#{account.id}:#{sub.provider_subscription_id}:2"}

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
  end
end
