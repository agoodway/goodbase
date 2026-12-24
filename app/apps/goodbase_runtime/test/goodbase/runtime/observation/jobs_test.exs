defmodule GoodBase.Runtime.Observation.JobsTest do
  use ExUnit.Case, async: false

  alias Ecto.Adapters.SQL.Sandbox
  alias GoodBase.Notifications.DeliverJob
  alias GoodBase.PgFlow.Telemetry
  alias GoodBase.Repo
  alias GoodBase.Runtime.Observation.{Cuts, Emitter, Jobs, Store}
  alias GoodBase.Runtime.Observation.Repo, as: Query

  @input %{"ids" => [], "private" => "input canary"}
  @runtime "ri_" <> String.duplicate("1", 32)

  setup tags do
    owner = Sandbox.start_owner!(Repo, shared: true)
    on_exit(fn -> Sandbox.stop_owner(owner) end)
    writer = start_supervised!(Store)
    callback = Jobs.callback()
    opts = [store: Store, jobs: callback, claim: &Cuts.claim/1]

    opts =
      if tags[:queries] do
        labels = %{{"db.query", "repo"} => MapSet.new(["GoodBase.Repo"])}
        [repo: Query.callback(), labels: labels] ++ opts
      else
        opts
      end

    start_supervised!({Emitter, opts})

    start_supervised!(
      {Cuts, store: Store, runtime_id: @runtime, enabled: Emitter.health().enabled}
    )

    ctx = %{
      epoch: Store.checkpoint().epoch,
      runtime_id: @runtime,
      principal: "test",
      deadline_us: 60_000_000
    }

    %{ctx: ctx, writer: writer, callback: callback}
  end

  test "disabled workers leave an unresolved enqueue even when the transaction rolls back", %{
    ctx: ctx
  } do
    refute GoodBase.PgFlow.enabled?()
    id = open(ctx)

    assert {:error, run} =
             Repo.transaction(fn ->
               {:ok, run} = request(fn -> Telemetry.enqueue(DeliverJob, @input) end)
               Repo.rollback(run)
             end)

    refute Repo.get(PgFlow.Schema.Run, run)
    assert [enqueue] = jobs()
    assert enqueue["attrs"] == %{"result" => "ok", "job" => "DeliverJob"}
    assert enqueue["evidence"] == "scoped"
    assert [%{family: :job, reason: :enqueue_unknown, count: 1}] = seal(ctx, id).coverage.gaps
  end

  @tag :queries
  test "a real PgFlow worker performs only the surviving notification and emits separate dispatch points" do
    assert {:error, :rollback} =
             Repo.transaction(fn ->
               {:ok, _} = request(fn -> Telemetry.enqueue(DeliverJob, @input) end)
               Repo.rollback(:rollback)
             end)

    input = %{@input | "ids" => [Ecto.UUID.generate()]}
    {:ok, run} = request(fn -> Telemetry.enqueue(DeliverJob, input) end)
    assert Repo.get!(PgFlow.Schema.Run, run).input == input

    if PgFlow.FlowRegistry.get(DeliverJob) == {:error, :not_found} do
      on_exit(fn -> PgFlow.FlowRegistry.unregister(DeliverJob) end)
    end

    opts = [
      repo: Repo,
      cron_backend: :disabled,
      jobs: [DeliverJob],
      min_poll_interval: 10,
      max_poll_interval: 50
    ]

    start_supervised!({PgFlow, opts})
    assert :ok = PgFlow.FlowStarter.await_ready()
    assert PgFlow.FlowStarter.healthy?()
    eventually(fn -> Enum.any?(jobs(), &(&1["attrs"]["signal"] == "stop")) end)
    stop_supervised!(PgFlow)

    assert [rolled_back, enqueue, dispatched, start, finish, completed] = jobs()
    refute rolled_back["run_id"] == enqueue["run_id"]
    assert start["attrs"] == %{"job" => "DeliverJob", "task_index" => 0, "attempt" => 1}
    assert start["evidence"] == "enqueue_run"
    assert start["parent_span_id"] == enqueue["span_id"]
    assert start["root_id"] == enqueue["root_id"]
    assert finish["span_id"] == start["span_id"]
    assert finish["phase"] == "stop"

    assert Enum.any?(events(), fn event ->
             event["kind"] == "db.query" and event["parent_span_id"] == start["span_id"] and
               event["root_id"] == enqueue["root_id"]
           end)

    assert dispatched["emitter_id"] == start["emitter_id"]
    refute completed["emitter_id"] == start["emitter_id"]

    for signal <- [dispatched, completed] do
      assert signal["kind"] == "job.signal"
      assert signal["phase"] == "point"
      assert signal["evidence"] == "unlinked"
      assert signal["run_id"] == enqueue["run_id"]
      refute signal["root_id"]
    end
  end

  test "retries keep one run, distinct spans and scoped children, restoring the caller after failure" do
    {:ok, run} = request(fn -> Telemetry.enqueue(DeliverJob, @input) end)

    request(fn ->
      outer = Emitter.capture_context()

      assert_raise RuntimeError, "failure canary", fn ->
        Telemetry.perform(DeliverJob, context(run, 1), fn ->
          :telemetry.execute([:pgflow, :worker, :task, :exception], %{duration: 999}, %{
            run_id: Ecto.UUID.dump!(run),
            task_index: 0,
            error: "error canary",
            output: @input
          })

          :telemetry.execute([:goodbase, :audit, :logged], %{}, %{
            action: "account.settings_updated"
          })

          raise "failure canary"
        end)
      end

      assert Emitter.capture_context() == outer
    end)

    assert %{} = Task.async(fn -> DeliverJob.perform(@input, context(run, 2)) end) |> Task.await()
    assert [enqueue, first, signal, failure, retry, stop] = jobs()
    assert first["attrs"]["attempt"] == 1
    assert retry["attrs"]["attempt"] == 2
    assert failure["phase"] == "exception"
    assert failure["span_id"] == first["span_id"]
    assert stop["span_id"] == retry["span_id"]
    refute first["span_id"] == retry["span_id"]
    assert signal["attrs"] == %{"signal" => "exception", "task_index" => 0}
    refute signal["duration_us"]
    assert signal["evidence"] == "unlinked"
    assert signal["run_id"] == enqueue["run_id"]

    for event <- [first, failure, retry, stop] do
      assert event["run_id"] == enqueue["run_id"]
      assert event["root_id"] == enqueue["root_id"]
      assert event["parent_span_id"] == enqueue["span_id"]
      assert event["evidence"] == "enqueue_run"
    end

    assert [audit] = Enum.filter(events(), &(&1["kind"] == "domain.event"))
    assert audit["parent_span_id"] == first["span_id"]
    encoded = Jason.encode!(events())
    refute encoded =~ "canary"
    refute encoded =~ run
  end

  test "an early worker and an unscoped enqueue cannot borrow an ambient root", %{ctx: ctx} do
    id = open(ctx)
    run = Ecto.UUID.generate()

    request(fn ->
      DeliverJob.perform(@input, context(run, 1))
      enqueue(String.upcase(run))
      DeliverJob.perform(@input, context(run, 2))
    end)

    other = Ecto.UUID.generate()
    enqueue(other)
    DeliverJob.perform(@input, context(other, 1))

    assert [early, terminal, enqueue, retry, _, orphan, independent, _] = jobs()
    assert early["run_id"] == retry["run_id"]
    assert early["evidence"] == "root"
    assert early["flags"] == ["enqueue_unknown"]
    assert terminal["root_id"] == early["root_id"]
    refute early["root_id"] == enqueue["root_id"]
    assert retry["parent_span_id"] == enqueue["span_id"]
    assert orphan["evidence"] == "unlinked"
    assert independent["flags"] == ["enqueue_unknown"]
    assert independent["evidence"] == "root"
    assert [%{family: :job, reason: :enqueue_unknown, count: 3}] = seal(ctx, id).coverage.gaps
  end

  test "the oldest run loses its edge at capacity even with a stalled writer", %{writer: writer} do
    first = Ecto.UUID.generate()
    last = Ecto.UUID.generate()
    :sys.suspend(writer)

    try do
      request(fn ->
        enqueue(first)
        for _ <- 1..1023, do: enqueue(Ecto.UUID.generate())
        enqueue(last)
      end)
    after
      :sys.resume(writer)
    end

    assert Store.checkpoint().losses[{:job, :mapping_lost}] == 1
    assert Store.checkpoint().losses[{:job, :ingress_busy}] > 0
    events()
    DeliverJob.perform(@input, context(first, 1))
    DeliverJob.perform(@input, context(last, 1))
    assert [evicted, _, retained, _] = Enum.take(jobs(), -4)
    assert evicted["flags"] == ["enqueue_unknown"]
    assert retained["evidence"] == "enqueue_run"
  end

  test "a killed worker leaves an open span without an invented terminal", %{ctx: ctx} do
    id = open(ctx)
    {:ok, run} = request(fn -> Telemetry.enqueue(DeliverJob, @input) end)

    {pid, ref} =
      spawn_monitor(fn ->
        Telemetry.perform(DeliverJob, context(run, 1), fn -> Process.exit(self(), :kill) end)
      end)

    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}, 1000
    assert [_, %{"phase" => "start"}] = jobs()
    assert [%{family: :job, reason: :open_span, count: 1}] = seal(ctx, id).coverage.gaps
  end

  test "job points and edge installation finish under writer suspension and sanitize failures", %{
    writer: writer
  } do
    run = Ecto.UUID.generate()
    :sys.suspend(writer)

    try do
      task =
        Task.async(fn ->
          request(fn ->
            :telemetry.execute([:goodbase, :jobs, :enqueue], %{}, %{
              result: :throw,
              label: "canary",
              run_id: run
            })

            enqueue(run)
          end)

          Telemetry.perform(DeliverJob, context(run, 1), fn -> "result canary" end)
        end)

      assert Task.await(task, 1000) == "result canary"
      {:ok, handle} = Store.ingress()
      staged = :ets.tab2list(handle.slots) |> :erlang.term_to_binary()
      refute staged =~ run
      refute staged =~ "canary"
    after
      :sys.resume(writer)
    end

    assert [failure, enqueue, start, _] = jobs()
    assert failure["attrs"] == %{"result" => "error", "job" => "other"}
    refute failure["run_id"]
    assert start["parent_span_id"] == enqueue["span_id"]
  end

  test "the cut reconciles an enqueue committed after its child", %{
    ctx: ctx,
    writer: writer
  } do
    id = open(ctx)
    {:ok, handle} = Store.ingress()
    run = Ecto.UUID.generate()
    :sys.suspend(writer)

    try do
      request(fn -> enqueue(run) end)

      [{slot, _}] =
        for {_, {_, row, _}} = entry <- :ets.tab2list(handle.slots),
            row.payload["kind"] == "job.enqueue",
            do: entry

      [{_, {_, delayed, _}}] = :ets.take(handle.slots, slot)
      DeliverJob.perform(@input, context(run, 1))
      assert :ok = Store.stage(handle, delayed)
    after
      :sys.resume(writer)
    end

    assert [start, finish, enqueue] = jobs()
    assert start["parent_span_id"] == enqueue["span_id"]
    assert finish["span_id"] == start["span_id"]
    assert seal(ctx, id).coverage.gaps == []
  end

  test "one job attachment repairs in place and a new epoch forgets all prior runs", %{
    callback: callback
  } do
    run = Ecto.UUID.generate()
    request(fn -> enqueue(run) end)
    assert [enqueue] = jobs()
    :ok = :telemetry.detach({Emitter, :job})
    assert %{intervals: %{job: _}} = Emitter.health()
    assert Store.checkpoint().losses[{:job, :handler_down}] == 1
    DeliverJob.perform(@input, context(run, 1))
    assert [_, retry, _] = jobs()
    assert retry["run_id"] == enqueue["run_id"]
    stop_supervised!(Cuts)
    stop_supervised!(Emitter)
    stop_supervised!(Store)
    start_supervised!(Store)
    start_supervised!({Emitter, store: Store})
    refute :job in Emitter.health().enabled
    enqueue(run)
    assert jobs() == []
    stop_supervised!(Emitter)
    start_supervised!({Emitter, store: Store, jobs: callback})
    DeliverJob.perform(@input, context(run, 2))
    assert [fresh, _] = jobs()
    refute fresh["run_id"] == retry["run_id"]
    assert fresh["flags"] == ["enqueue_unknown"]
  end

  test "claimed roots admit retries during grace and never backfill a sealed cut", %{ctx: ctx} do
    socket = %Phoenix.LiveView.Socket{
      view: GoodBaseWeb.AccountSettingsLive,
      transport_pid: self(),
      root_pid: self()
    }

    meta = %{socket: socket, uri: nil, params: %{}, session: %{}, event: "save"}
    :telemetry.span([:phoenix, :live_view, :mount], meta, fn -> {:ok, meta} end)
    view = hd(events())["view_id"]
    selector = %{view_id: view, view: "GoodBaseWeb.AccountSettingsLive", event: "save"}
    opts = %{selector: selector, ttl_ms: 10_000, grace_ms: 300, retry_digest: nil}
    {:ok, session} = Cuts.open(ctx, opts)
    id = session.cut.observation_id
    run = Ecto.UUID.generate()
    :telemetry.span([:phoenix, :live_view, :handle_event], meta, fn -> {enqueue(run), meta} end)
    DeliverJob.perform(@input, context(run, 1))
    assert [_, _, _] = jobs()
    {:ok, _} = Cuts.stop(ctx, id)
    DeliverJob.perform(@input, context(run, 2))
    assert seal(ctx, id).coverage.gaps == []
    DeliverJob.perform(@input, context(run, 3))
    assert length(jobs()) == 7
    query = %{kind: "job.perform", root_id: nil, limit: 10, traversal: :first}
    {:ok, page} = Cuts.events(ctx, id, query)

    assert Enum.map(page.events, &{&1["attrs"]["attempt"], &1["late"]}) == [
             {1, false},
             {1, false},
             {2, true},
             {2, true}
           ]
  end

  defp context(run, attempt) do
    PgFlow.Context.new(
      run_id: run,
      step_slug: :private,
      task_index: 0,
      attempt: attempt,
      repo: Repo,
      flow_input: @input
    )
  end

  defp enqueue(run) do
    :telemetry.execute([:goodbase, :jobs, :enqueue], %{}, %{
      label: :notification_deliver,
      result: :ok,
      run_id: run
    })
  end

  defp request(fun) do
    :telemetry.span([:phoenix, :router_dispatch], %{conn: %{method: "POST"}, log: false}, fn ->
      {fun.(), %{}}
    end)
  end

  defp open(ctx) do
    opts = %{selector: :window, ttl_ms: 10_000, grace_ms: 0, retry_digest: nil}
    {:ok, session} = Cuts.open(ctx, opts)
    session.cut.observation_id
  end

  defp seal(ctx, id) do
    {:ok, _} = Cuts.stop(ctx, id)
    eventually(fn -> match?({:ok, %{cut: %{state: :sealed}}}, Cuts.get(ctx, id)) end)
    {:ok, session} = Cuts.get(ctx, id)
    session.cut
  end

  defp jobs, do: Enum.filter(events(), &String.starts_with?(&1["kind"], "job."))

  defp events do
    eventually(fn -> Store.checkpoint().pending == 0 end)
    now = Store.checkpoint()

    {:ok, batch} =
      Store.scan(%{epoch: now.epoch, after_seq: 0, through_seq: now.latest_seq, limit: 2000})

    Enum.map(batch.rows, & &1.payload)
  end

  defp eventually(fun, attempts \\ 500)
  defp eventually(fun, 0), do: assert(fun.())

  defp eventually(fun, attempts) do
    unless fun.() do
      Process.sleep(10)
      eventually(fun, attempts - 1)
    end
  end
end
