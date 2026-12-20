defmodule GoodBase.Webhooks.CDCTest do
  use GoodBase.DataCase, async: false
  import GoodBase.AccountsFixtures
  import GoodBase.WebhooksFixtures
  alias GoodBase.Webhooks
  alias GoodBase.Webhooks.{Catalog, CDCDestination, CDCSource, Delivery, Event}

  @route %{"type" => "cdc:created", "fields" => ["id"]}
  defp deliver(change) do
    {:ok, result} = Repo.transaction(fn -> CDCDestination.deliver(change, @route) end)
    result
  end

  setup do
    original = Application.fetch_env!(:goodbase_webhooks, Webhooks)
    source = Application.get_env(:goodbase_webhooks, CDCSource)

    on_exit(fn ->
      Application.put_env(:goodbase_webhooks, Webhooks, original)

      if source,
        do: Application.put_env(:goodbase_webhooks, CDCSource, source),
        else: Application.delete_env(:goodbase_webhooks, CDCSource)
    end)

    Application.put_env(
      :goodbase_webhooks,
      Webhooks,
      Keyword.update!(original, :sources, &(&1 ++ [CDCSource]))
    )

    Application.put_env(:goodbase_webhooks, CDCSource,
      types: [{"created", "Created", "public.orders", "insert", %{"id" => 1}}]
    )

    account = account_fixture()

    change = %{
      "operation" => "insert",
      "table" => "public.orders",
      "account_id" => account.id,
      "occurred_at" => DateTime.to_iso8601(DateTime.utc_now()),
      "fields" => %{"id" => 42},
      "lsn" => "0/1"
    }

    %{account: account, change: change}
  end

  def key, do: "cdc"
  def name, do: "Collision"
  def types, do: []

  test "another source cannot claim CDC wildcard subscribers" do
    Application.put_env(:goodbase_webhooks, Webhooks, sources: [__MODULE__])

    assert_raise ArgumentError,
                 "reserved webhook source cdc",
                 &Catalog.validate!/0
  end

  test "catalog and dispatch are account scoped", %{account: account, change: change} do
    assert :ok == CDCDestination.validate!(change, @route)

    assert_raise ArgumentError, fn ->
      CDCDestination.validate!(change, %{@route | "type" => "cdc:unknown"})
    end

    assert :ok == deliver(change)

    assert {:reject, :missing_account} ==
             deliver(%{change | "account_id" => Ecto.UUID.generate()})

    wildcard = endpoint_fixture(account, event_types: ["cdc:*"])
    exact = endpoint_fixture(account, event_types: ["cdc:created"])
    endpoint_fixture(account, event_types: ["cdc:*"], enabled: false, disabled_reason: :manual)
    endpoint_fixture(account_fixture(), event_types: ["cdc:*"])
    assert {:ok, id} = deliver(change)
    endpoints = Repo.all(from d in Delivery, where: d.event_id == ^id, select: d.endpoint_id)
    assert Enum.sort(endpoints) == Enum.sort([wildcard.id, exact.id])

    assert Jason.decode!(Repo.get!(Event, id).body)["data"] ==
             Map.take(change, ~w(table operation fields))
  end

  test "failure after acceptance rolls back events, deliveries and jobs", %{
    account: account,
    change: change
  } do
    endpoint_fixture(account, event_types: ["cdc:*"])

    assert {:error, {:after_emit, event_id, delivery_id}} =
             Repo.transaction(fn ->
               assert {:ok, id} = deliver(change)
               delivery = Repo.get_by!(Delivery, event_id: id)
               assert enqueued?(delivery.id)
               Repo.rollback({:after_emit, id, delivery.id})
             end)

    refute Repo.get(Event, event_id)
    refute Repo.get(Delivery, delivery_id)
    refute enqueued?(delivery_id)
  end

  defp enqueued?(id) do
    Repo.exists?(
      from r in "runs",
        prefix: "pgflow",
        where:
          r.flow_slug == "webhook_deliver" and fragment("?->'ids' @> ?::jsonb", r.input, ^[id])
    )
  end

  test "oversize is terminal", %{account: account, change: change} do
    endpoint_fixture(account, event_types: ["cdc:*"])

    assert {:error, :payload_too_large} =
             Repo.transaction(fn ->
               {:reject, reason} =
                 CDCDestination.deliver(
                   put_in(change, ["fields", "id"], String.duplicate("x", 262_144)),
                   @route
                 )

               Repo.rollback(reason)
             end)
  end
end
