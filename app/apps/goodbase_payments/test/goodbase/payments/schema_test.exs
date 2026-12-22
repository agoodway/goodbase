defmodule GoodBase.Payments.SchemaTest do
  use GoodBase.DataCase, async: true

  import GoodBase.AccountsFixtures

  alias GoodBase.Payments
  alias GoodBase.Payments.{Customer, Invoice, Subscription, SubscriptionItem}

  test "mirrors customers, subscriptions, items, invoices, and enforces one live subscription per account" do
    account = account_fixture()

    {:ok, customer} =
      %Customer{}
      |> Customer.changeset(%{
        account_id: account.id,
        provider_customer_id: "cus_schema_1",
        livemode: false,
        email: "billing@example.com",
        currency: "EUR"
      })
      |> Repo.insert()

    assert customer.currency == "eur"
    assert Payments.customer_for_account(account.id).id == customer.id

    assert {:error, changeset} =
             %Customer{}
             |> Customer.changeset(%{
               account_id: account.id,
               provider_customer_id: "cus_schema_2",
               livemode: false
             })
             |> Repo.insert()

    assert "has already been taken" in errors_on(changeset).account_id

    now = DateTime.utc_now()

    {:ok, ended} =
      %Subscription{}
      |> Subscription.changeset(%{
        account_id: account.id,
        customer_id: customer.id,
        provider_subscription_id: "sub_ended_1",
        livemode: false,
        plan_key: "team",
        status: :ended,
        provider_status: "canceled",
        currency: "eur"
      })
      |> Repo.insert()

    assert ended.status == :ended
    refute Payments.access?(account.id, now)

    {:ok, active} =
      %Subscription{}
      |> Subscription.changeset(%{
        account_id: account.id,
        customer_id: customer.id,
        provider_subscription_id: "sub_active_1",
        livemode: false,
        plan_key: "team",
        status: :active,
        provider_status: "active",
        currency: "eur",
        presentment_currency: "USD"
      })
      |> Repo.insert()

    assert active.presentment_currency == "usd"

    assert {:error, dup_sub} =
             %Subscription{}
             |> Subscription.changeset(%{
               account_id: account.id,
               customer_id: customer.id,
               provider_subscription_id: "sub_active_2",
               livemode: false,
               plan_key: "scale",
               status: :trialing,
               provider_status: "trialing"
             })
             |> Repo.insert()

    assert "has already been taken" in errors_on(dup_sub).account_id

    {:ok, item} =
      %SubscriptionItem{}
      |> SubscriptionItem.changeset(%{
        subscription_id: active.id,
        provider_item_id: "si_1",
        provider_price_id: "price_1",
        role: :seat,
        quantity: 5,
        current_period_start: now,
        current_period_end: DateTime.add(now, 30 * 86_400, :second)
      })
      |> Repo.insert()

    {:ok, invoice} =
      %Invoice{}
      |> Invoice.changeset(%{
        account_id: account.id,
        customer_id: customer.id,
        subscription_id: active.id,
        provider_invoice_id: "in_1",
        livemode: false,
        status: "paid",
        currency: "EUR",
        amount_due: 2700,
        amount_paid: 2700,
        presentment_currency: "USD",
        presentment_amount: 2950
      })
      |> Repo.insert()

    assert invoice.currency == "eur"
    assert invoice.presentment_currency == "usd"

    live = Payments.live_subscription(account.id)
    assert live.id == active.id
    assert Enum.map(live.items, & &1.id) == [item.id]
    assert Payments.access?(account.id, now)
  end
end
