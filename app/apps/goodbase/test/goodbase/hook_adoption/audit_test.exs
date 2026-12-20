defmodule GoodBase.HookAdoption.AuditTest do
  use GoodBase.DataCase, async: false
  use Mimic

  alias GoodBase.{Audit, TestEnv}
  alias GoodBase.Audit.{DeliverJob, Sinks.GoodAudit}

  defmodule Local do
    def enabled?, do: true
    def mode, do: :sync
    def audit_database_local?, do: true

    def deliver(entry) do
      send(self(), {:local, entry})
      Process.get(:result, :ok)
    end
  end

  defmodule External do
    def enabled?, do: true
    def mode, do: :sync

    def deliver(_) do
      send(self(), :external)
      :ok
    end
  end

  defmodule Queued do
    def enabled?, do: true
    def mode, do: :async

    def deliver(entry) do
      send(self(), {:delivered, entry})
      :ok
    end
  end

  setup do
    TestEnv.put_env_on_exit(:goodbase, Audit, sinks: [Queued, Local, GoodAudit])
  end

  defp log, do: Audit.log({:system, "cron", "A"}, "run", {"job", 1})

  defp jobs do
    Repo.all(from r in "runs", prefix: "pgflow", select: {r.flow_slug, r.input})
  end

  test "one named job survives commit and delivers once, removed sinks fail" do
    assert {:ok, :ok} = Repo.transaction(&log/0)
    assert_received {:local, entry}
    assert entry["external_tenant_id"] == "A"
    assert [{"audit_deliver", %{"entry" => ^entry, "sink" => name} = input}] = jobs()
    assert name == Atom.to_string(Queued)
    refute_received {:delivered, _}
    assert %{} = DeliverJob.run(input)
    assert_received {:delivered, ^entry}
    TestEnv.merge_keyword_env(:goodbase, Audit, sinks: [Local])
    assert_raise ArgumentError, "unregistered audit sink", fn -> DeliverJob.run(input) end
    refute_received {:delivered, _}
    refute_received {:local, _}
  end

  test "each async sink gets its own named job for the same entry" do
    TestEnv.merge_keyword_env(:goodbase, Audit, api_key: "test", base_url: "https://audit.test")
    assert {:ok, :ok} = Repo.transaction(&log/0)
    assert_received {:local, entry}

    names =
      Enum.map(jobs(), fn {"audit_deliver", %{"sink" => name, "entry" => ^entry}} -> name end)

    assert Enum.sort(names) == Enum.sort(Enum.map([Queued, GoodAudit], &Atom.to_string/1))
  end

  test "a separate PgFlow repository keeps the entire group on the original path" do
    TestEnv.put_env_on_exit(:pgflow, :repo, OtherRepo)
    ref = :telemetry_test.attach_event_handlers(self(), [[:goodbase, :hooks, :dispatch, :start]])

    expect(PgFlow, :enqueue, fn DeliverJob, %{"entry" => entry} ->
      send(self(), {:queued, entry})
      {:ok, "run"}
    end)

    assert {:ok, :ok} = Repo.transaction(&log/0)
    assert [{:queued, entry}, {:local, entry}] = trace(ref)
  end

  test "sync failure and outer rollback undo the preceding enqueue" do
    Process.put(:result, {:error, :failed})
    assert_raise RuntimeError, ~r/not delivered/, fn -> Repo.transaction(&log/0) end
    assert_received {:local, _}
    assert jobs() == []
    Process.delete(:result)

    assert {:error, :abort} =
             Repo.transaction(fn ->
               :ok = log()
               assert [_] = jobs()
               Repo.rollback(:abort)
             end)

    assert jobs() == []
  end

  test "enqueue failure stops the group without retry or later sinks" do
    expect(PgFlow, :enqueue, fn DeliverJob, _ -> {:error, :failed} end)
    assert_raise RuntimeError, ~r/not enqueued/, fn -> Repo.transaction(&log/0) end
    refute_received {:local, _}
    assert jobs() == []
  end

  test "both sinkless and named GoodAudit jobs post once and preserve the returned id" do
    pid = self()

    plug = fn conn ->
      send(pid, :post)

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(201, ~s({"data":{"id":"ga"}}))
    end

    TestEnv.merge_keyword_env(:goodbase, Audit,
      api_key: "test",
      base_url: "https://audit.test",
      req_options: [plug: plug]
    )

    legacy = %{"entry" => %{"action" => "run"}}

    for input <- [legacy, Map.put(legacy, "sink", Atom.to_string(GoodAudit))] do
      assert %{"id" => "ga"} = DeliverJob.run(input)
      assert_received :post
      refute_received :post
    end
  end

  test "a managed local group enqueues before the sync sink inside one host action" do
    start = [:goodbase, :hooks, :dispatch, :start]
    stop = [:goodbase, :hooks, :dispatch, :stop]
    queued = [:pgflow, :run, :started]
    ref = :telemetry_test.attach_event_handlers(self(), [start, stop, queued])
    assert {:ok, :ok} = Repo.transaction(&log/0)

    assert [
             {^start, ^ref, _, %{key: "audit.sinks.deliver", kind: :action, account_id: nil}},
             {^queued, ^ref, _, %{flow_slug: "audit_deliver"}},
             {:local, %{"action" => "run"}},
             {^stop, ^ref, _, %{outcome: :ok}}
           ] = trace(ref)
  end

  defp trace(ref) do
    receive do
      {_, ^ref, _, _} = event -> [event | trace(ref)]
      {:queued, _} = event -> [event | trace(ref)]
      {:local, _} = event -> [event | trace(ref)]
      :external -> [:external | trace(ref)]
    after
      0 -> []
    end
  end

  test "outside transactions and mixed external groups keep the original ordered path" do
    ref = :telemetry_test.attach_event_handlers(self(), [[:goodbase, :hooks, :dispatch, :start]])
    assert :ok = log()
    assert [{:local, _}] = trace(ref)
    TestEnv.merge_keyword_env(:goodbase, Audit, sinks: [Local, Queued, External])
    assert {:ok, :ok} = Repo.transaction(&log/0)
    assert [{:local, _}, :external] = trace(ref)
    assert [{"audit_deliver", _}, {"audit_deliver", _}] = jobs()
  end
end
