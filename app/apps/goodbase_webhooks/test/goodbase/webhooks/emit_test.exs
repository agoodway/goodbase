defmodule GoodBase.Webhooks.EmitTest do
  use GoodBase.DataCase, async: false

  import GoodBase.AccountsFixtures
  import GoodBase.WebhooksFixtures

  alias GoodBase.{TestEnv, Webhooks, Workloads}
  alias GoodBase.Webhooks.{DeliverJob, Delivery, Event, Receiver, Vault}

  setup do
    %{account: account_fixture()}
  end

  defp runs do
    Repo.all(
      from r in "runs",
        prefix: "pgflow",
        where: r.flow_slug == "webhook_deliver",
        select: r.input
    )
  end

  test "a rolled-back emit leaves nothing", %{account: account} do
    endpoint_fixture(account, event_types: ["example:ping"])

    Repo.transaction(fn ->
      {:ok, %Event{}} = Webhooks.emit(account.id, "example:ping", %{"n" => 1})
      Repo.rollback(:nope)
    end)

    assert Repo.aggregate(Event, :count) == 0
    assert Repo.aggregate(Delivery, :count) == 0
    assert runs() == []
  end

  test "skip_endpoints leaves those subscribers out of one event", %{account: account} do
    kept = endpoint_fixture(account, event_types: ["example:ping"])
    skipped = endpoint_fixture(account, event_types: ["example:ping"])

    {:ok, %Event{}} =
      Webhooks.emit(account.id, "example:ping", %{}, skip_endpoints: [skipped.id])

    assert Repo.all(from d in Delivery, select: d.endpoint_id) == [kept.id]

    # Skipping every subscriber records no event.
    assert {:ok, nil} =
             Webhooks.emit(account.id, "example:ping", %{}, skip_endpoints: [kept.id, skipped.id])

    assert Repo.aggregate(Event, :count) == 1
  end

  test "a core-only producer queues delivery for a Webhooks-only worker", %{account: account} do
    TestEnv.put_env_on_exit(:goodbase, PgFlow, repo: Repo, signal_strategy: :polling)
    TestEnv.put_env_on_exit(:goodbase, :workload_selector, "goodbase:pgflow")
    TestEnv.put_env_on_exit(:goodbase, :selected_workloads, MapSet.new())
    Workloads.configure!()

    assert {:ok, {_, [%{id: Vault}]}} = Webhooks.Supervisor.init([])
    assert :disabled = Webhooks.Supervisor.start_worker(DeliverJob)
    %{url: url} = Receiver.start(&Plug.Conn.send_resp(&1, 204, ""))
    endpoint_fixture(account, url: url)
    {:ok, event} = Repo.transact(fn -> Webhooks.emit(account.id, "example:ping", %{}) end)
    assert [%{"ids" => [id]}] = runs()
    assert Repo.get!(Delivery, id).status == :pending
    refute_received {:webhook, _}

    Application.put_env(:goodbase, :workload_selector, "goodbase_webhooks")
    Workloads.configure!()
    assert {:ok, {_, [%{id: Vault}, %{id: :workers}]}} = Webhooks.Supervisor.init([])
    assert [executor] = GoodBase.PgFlow.children()
    start_supervised!(executor)
    assert {:ok, _} = Webhooks.Supervisor.start_worker(DeliverJob)
    assert_receive {:webhook, %{body: body}}, 5_000
    assert Jason.decode!(body)["id"] == event.id
  end

  test "one delivery per subscribed, enabled endpoint in the account, in one job", %{
    account: account
  } do
    a = endpoint_fixture(account, event_types: ["example:ping"])
    b = endpoint_fixture(account, event_types: ["example:*"])
    endpoint_fixture(account, event_types: ["example:order_paid"])

    endpoint_fixture(account,
      event_types: ["example:ping"],
      enabled: false,
      disabled_reason: :manual
    )

    endpoint_fixture(account_fixture(), event_types: ["example:ping"])

    {:ok, event} = Webhooks.emit(account.id, "example:ping", %{"n" => 1})

    deliveries = Repo.all(from d in Delivery, where: d.event_id == ^event.id)
    assert deliveries |> Enum.map(& &1.endpoint_id) |> Enum.sort() == Enum.sort([a.id, b.id])
    assert Enum.all?(deliveries, &(&1.status == :pending and &1.next_attempt_at))

    assert [%{"ids" => ids}] = runs()
    assert Enum.sort(ids) == deliveries |> Enum.map(& &1.id) |> Enum.sort()
  end

  test "the body is the envelope, fixed at emit time", %{account: account} do
    endpoint_fixture(account)
    {:ok, event} = Webhooks.emit(account.id, "example:ping", %{"n" => [1, %{"x" => "y"}]})

    assert %{
             "id" => id,
             "type" => "example:ping",
             "occurred_at" => occurred_at,
             "account" => slug,
             "data" => %{"n" => [1, %{"x" => "y"}]}
           } = Jason.decode!(Repo.get!(Event, event.id).body)

    assert id == event.id
    assert slug == account.slug
    assert {:ok, _, 0} = DateTime.from_iso8601(occurred_at)
  end

  test "no subscriber: nothing inserted", %{account: account} do
    endpoint_fixture(account, event_types: ["example:order_paid"])
    assert {:ok, nil} = Webhooks.emit(account.id, "example:ping", %{})
    assert Repo.aggregate(Event, :count) == 0
    assert runs() == []
  end

  test "refuses unknown types, atom keys and oversized bodies", %{account: account} do
    endpoint_fixture(account)

    assert_raise ArgumentError, fn -> Webhooks.emit(account.id, "example:nope", %{}) end
    assert_raise ArgumentError, fn -> Webhooks.emit(account.id, "example:ping", %{n: 1}) end

    assert_raise ArgumentError, fn ->
      Webhooks.emit(account.id, "example:ping", %{"deep" => [%{n: 1}]})
    end

    big = %{"blob" => String.duplicate("a", 256 * 1024)}
    assert {:error, :payload_too_large} = Webhooks.emit(account.id, "example:ping", big)
    assert Repo.aggregate(Event, :count) == 0
  end
end
