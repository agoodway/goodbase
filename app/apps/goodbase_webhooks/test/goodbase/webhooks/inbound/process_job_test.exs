defmodule GoodBase.Webhooks.Inbound.ProcessJobTest do
  use GoodBase.DataCase, async: false

  import Ecto.Query
  import GoodBase.AccountsFixtures
  import GoodBase.InboundWebhooksFixtures

  alias GoodBase.Accounts.Account
  alias GoodBase.Repo
  alias GoodBase.Webhooks.Inbound.{Attempt, Event, ProcessJob}

  defmodule DispatchHandler do
    use GoodBase.Webhooks.Inbound.Handler,
      key: "dispatch_test",
      name: "Dispatch Test"

    @impl true
    def handle_event(%{event_type: "ok", payload: %{"ping" => true}}), do: :ok
    def handle_event(%{event_type: "ignore"}), do: :ignore
    def handle_event(%{event_type: "permanent"}), do: {:error, :permanent, "bad schema"}
    def handle_event(%{event_type: "transient"}), do: {:error, :timeout}
    def handle_event(%{event_type: "crash"}), do: raise("boom")
  end

  defmodule AccountScopedTestHandler do
    use GoodBase.Webhooks.Inbound.Handler,
      key: "acct_scoped_job",
      name: "Account Scoped Job",
      scope: :account

    @impl true
    def handle_event(%{account_id: account_id, payload: %{"name" => name}}) do
      Account
      |> Repo.get!(account_id)
      |> Ecto.Changeset.change(name: name)
      |> Repo.update!()

      :ok
    end
  end

  defmodule WithdrawnAccountHandler do
    use GoodBase.Webhooks.Inbound.Handler,
      key: "acct_scoped_job",
      name: "Account Scoped Job (Withdrawn)",
      scope: :installation

    @impl true
    def handle_event(_event) do
      if pid = Process.get(:account_handler_test_pid) do
        send(pid, :should_not_run)
      end

      :ok
    end
  end

  setup do
    prev = Application.get_env(:goodbase_webhooks, GoodBase.Webhooks.Inbound)

    Application.put_env(:goodbase_webhooks, GoodBase.Webhooks.Inbound,
      handlers: [GoodBase.Webhooks.Inbound.Example, DispatchHandler]
    )

    on_exit(fn ->
      case prev do
        nil -> Application.delete_env(:goodbase_webhooks, GoodBase.Webhooks.Inbound)
        val -> Application.put_env(:goodbase_webhooks, GoodBase.Webhooks.Inbound, val)
      end
    end)

    %{endpoint: inbound_endpoint_fixture(handler: "dispatch_test")}
  end

  defp runs_count do
    Repo.aggregate(
      from(r in "runs", prefix: "pgflow", where: r.flow_slug == "webhook_inbound_process"),
      :count
    )
  end

  defp attempts_for(event_id) do
    Repo.all(from a in Attempt, where: a.event_id == ^event_id, order_by: [asc: a.attempted_at])
  end

  test "processes :ok, :ignore, and permanent errors without retrying", %{endpoint: ep} do
    ok_ev =
      inbound_event_fixture(ep,
        event_type: "ok",
        raw_body: ~s|{"ping":true}|
      )

    ignore_ev = inbound_event_fixture(ep, event_type: "ignore", raw_body: "{}")
    perm_ev = inbound_event_fixture(ep, event_type: "permanent", raw_body: "{}")

    before = runs_count()

    assert ProcessJob.run(%{"ids" => [ok_ev.id, ignore_ev.id, perm_ev.id]}) == %{
             "processed" => 1,
             "ignored" => 1,
             "failed" => 1
           }

    assert runs_count() == before

    ok_reloaded = Repo.get!(Event, ok_ev.id)
    assert ok_reloaded.status == :processed
    assert %DateTime{} = ok_reloaded.processed_at
    assert ok_reloaded.attempt_count == 1
    assert [%Attempt{outcome: :processed, error: nil}] = attempts_for(ok_ev.id)

    ignore_reloaded = Repo.get!(Event, ignore_ev.id)
    assert ignore_reloaded.status == :ignored
    assert [%Attempt{outcome: :ignored}] = attempts_for(ignore_ev.id)

    perm_reloaded = Repo.get!(Event, perm_ev.id)
    assert perm_reloaded.status == :failed
    assert perm_reloaded.last_error == "bad schema"
    assert [%Attempt{outcome: :failed, error: "bad schema"}] = attempts_for(perm_ev.id)
  end

  test "retries transient errors and crashes up to attempt 8 then marks failed", %{endpoint: ep} do
    ev = inbound_event_fixture(ep, event_type: "transient", raw_body: "{}")
    before = runs_count()

    assert ProcessJob.run(%{"ids" => [ev.id]}) == %{"retrying" => 1}
    assert runs_count() == before + 1

    reloaded = Repo.get!(Event, ev.id)
    assert reloaded.status == :pending
    assert reloaded.attempt_count == 1
    assert DateTime.diff(reloaded.next_attempt_at, DateTime.utc_now()) >= 3
    assert reloaded.last_error == ":timeout"

    # Crash on attempt 8 marks failed and schedules nothing.
    crash_ev = inbound_event_fixture(ep, event_type: "crash", raw_body: "{}", attempt_count: 7)
    before2 = runs_count()

    assert ProcessJob.run(%{"ids" => [crash_ev.id]}) == %{"failed" => 1}
    assert runs_count() == before2

    crash_reloaded = Repo.get!(Event, crash_ev.id)
    assert crash_reloaded.status == :failed
    assert crash_reloaded.attempt_count == 8
    assert crash_reloaded.last_error =~ "boom"
  end

  test "respects leases, reclaims expired leases, and handles unknown handlers", %{endpoint: ep} do
    now = DateTime.utc_now()

    leased =
      inbound_event_fixture(ep,
        event_type: "ok",
        raw_body: ~s|{"ping":true}|,
        lease_until: DateTime.add(now, 30)
      )

    assert ProcessJob.run(%{"ids" => [leased.id]}) == %{"skipped" => 1}
    assert attempts_for(leased.id) == []

    # Expired lease is reclaimed.
    Repo.update_all(from(e in Event, where: e.id == ^leased.id),
      set: [lease_until: DateTime.add(now, -5)]
    )

    assert ProcessJob.run(%{"ids" => [leased.id]}) == %{"processed" => 1}

    # Unknown handler marks failed permanently.
    unknown = inbound_event_fixture(ep, handler: "removed_handler", raw_body: "{}")
    assert ProcessJob.run(%{"ids" => [unknown.id]}) == %{"failed" => 1}
    assert Repo.get!(Event, unknown.id).last_error =~ "unknown handler"
  end

  test "manual replay runs failed events without incrementing attempt_count or scheduling retries",
       %{endpoint: ep} do
    failed_ev =
      inbound_event_fixture(ep,
        event_type: "transient",
        raw_body: "{}",
        status: :failed,
        attempt_count: 8,
        next_attempt_at: nil
      )

    before = runs_count()
    assert ProcessJob.run(%{"ids" => [failed_ev.id], "manual" => true}) == %{"failed" => 1}
    assert runs_count() == before

    reloaded = Repo.get!(Event, failed_ev.id)
    assert reloaded.status == :failed
    assert reloaded.attempt_count == 8
    assert [%Attempt{manual: true, outcome: :failed}] = attempts_for(failed_ev.id)

    # A replay that now succeeds marks processed.
    Repo.update_all(from(e in Event, where: e.id == ^failed_ev.id),
      set: [event_type: "ok", raw_body: ~s|{"ping":true}|]
    )

    assert ProcessJob.run(%{"ids" => [failed_ev.id], "manual" => true}) == %{"processed" => 1}
    assert Repo.get!(Event, failed_ev.id).status == :processed
  end

  test "delivery and replay write only to the receiver's account and stop when eligibility is withdrawn" do
    account_a = account_fixture(%{name: "Receiver account"})
    account_b = account_fixture(%{name: "Other account"})

    Application.put_env(:goodbase_webhooks, GoodBase.Webhooks.Inbound,
      handlers: [AccountScopedTestHandler]
    )

    Process.put(:account_handler_test_pid, self())
    on_exit(fn -> Process.delete(:account_handler_test_pid) end)

    ep_a = inbound_endpoint_fixture(account_id: account_a.id, handler: "acct_scoped_job")

    ev =
      inbound_event_fixture(ep_a,
        event_type: "account.renamed",
        raw_body: Jason.encode!(%{"account_id" => account_b.id, "name" => "Name from webhook"})
      )

    assert ProcessJob.run(%{"ids" => [ev.id]}) == %{"processed" => 1}
    assert Repo.reload!(account_a).name == "Name from webhook"
    assert Repo.reload!(account_b).name == "Other account"

    account_a |> Repo.reload!() |> Ecto.Changeset.change(name: "Before replay") |> Repo.update!()
    assert ProcessJob.run(%{"ids" => [ev.id], "manual" => true}) == %{"processed" => 1}
    assert Repo.reload!(account_a).name == "Name from webhook"
    assert Repo.reload!(account_b).name == "Other account"

    # Withdraw account eligibility (handler switched back to :installation).
    Application.put_env(:goodbase_webhooks, GoodBase.Webhooks.Inbound,
      handlers: [WithdrawnAccountHandler]
    )

    queued_ev =
      inbound_event_fixture(ep_a,
        event_type: "invoice.paid",
        raw_body: ~s|{"amount":100}|
      )

    # Scheduled queued run refuses to invoke the handler.
    assert ProcessJob.run(%{"ids" => [queued_ev.id]}) == %{"failed" => 1}
    refute_received :should_not_run
    reloaded = Repo.get!(Event, queued_ev.id)
    assert reloaded.status == :failed
    assert reloaded.last_error =~ "not eligible"

    # Manual replay run also refuses to invoke the handler.
    assert ProcessJob.run(%{"ids" => [ev.id], "manual" => true}) == %{"failed" => 1}
    refute_received :should_not_run
  end
end
