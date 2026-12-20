defmodule GoodBase.PgFlowTest do
  use ExUnit.Case, async: false
  use Mimic

  alias GoodBase.PgFlow, as: GoodBasePgFlow
  alias GoodBase.TestEnv
  alias PgFlow.Queries.Pgmq
  alias PgFlow.Signal.Notify

  @core {:goodbase, :pgflow}
  @audio {:media, :audio}

  defmodule FakeJob do
    def __pgflow_definition__, do: %{slug: :Fake_Job}
  end

  setup do
    for key <- [PgFlow, GoodBasePgFlow, :extra_pgflow_jobs, :extra_pgflow_flows] do
      original = Application.fetch_env(:goodbase, key)

      on_exit(fn ->
        case original do
          {:ok, value} -> Application.put_env(:goodbase, key, value)
          :error -> Application.delete_env(:goodbase, key)
        end
      end)
    end

    Application.delete_env(:goodbase, PgFlow)
    Application.delete_env(:goodbase, GoodBasePgFlow)
    Application.put_env(:goodbase, :extra_pgflow_jobs, [])
    Application.put_env(:goodbase, :extra_pgflow_flows, [])
    TestEnv.put_env_on_exit(:goodbase, :extra_pgflow_consumers, audio: @audio, images: :images)
    TestEnv.put_env_on_exit(:goodbase, :selected_workloads, MapSet.new([@core]))
    TestEnv.put_env_on_exit(:pgflow, :repo, GoodBase.Repo)
  end

  describe "enabled?/0 and runtime_opts/0" do
    test "returns false and nil when PgFlow is unset or false" do
      refute GoodBasePgFlow.enabled?()
      assert GoodBasePgFlow.runtime_opts() == nil

      TestEnv.put_env_on_exit(:goodbase, PgFlow, false)
      refute GoodBasePgFlow.enabled?()
      assert GoodBasePgFlow.runtime_opts() == nil
    end

    test "registers the push worker only when APNs is configured" do
      Application.put_env(:goodbase, PgFlow, repo: GoodBase.Repo, jobs: [JobA])
      assert GoodBasePgFlow.runtime_opts()[:jobs] == [JobA]
      GoodBase.NotificationsFixtures.configure_apns()
      assert GoodBasePgFlow.runtime_opts()[:jobs] == [JobA, GoodBase.Notifications.PushJob]
    end

    test "merges base, extra, and user PgFlow jobs, flows, and options in order without duplicates" do
      Application.put_env(:goodbase, PgFlow,
        repo: GoodBase.Repo,
        jobs: [JobA, JobB],
        flows: [FlowA],
        max_concurrency: 10,
        signal_strategy: :notify
      )

      Application.put_env(:goodbase, :extra_pgflow_jobs,
        app_one: [JobB, JobC, nil, false],
        app_two: JobD,
        disabled: false
      )

      Application.put_env(:goodbase, :extra_pgflow_flows,
        app_one: FlowB,
        app_two: [FlowA, FlowC],
        disabled: false
      )

      Application.put_env(:goodbase, GoodBasePgFlow,
        jobs: [JobC, JobE, false],
        flows: [FlowD, nil],
        max_concurrency: 25,
        signal_strategy: :polling
      )

      assert GoodBasePgFlow.enabled?()

      opts = GoodBasePgFlow.runtime_opts()
      assert opts[:repo] == GoodBase.Repo
      assert opts[:max_concurrency] == 25
      assert opts[:signal_strategy] == :polling
      assert opts[:jobs] == [JobA, JobB, JobC, JobD, JobE]
      assert opts[:flows] == [FlowA, FlowB, FlowC, FlowD]
    end
  end

  describe "children/0" do
    test "selection cannot enable disabled PgFlow" do
      Application.put_env(:goodbase, :selected_workloads, MapSet.new([@core, @audio]))
      Application.put_env(:goodbase, PgFlow, false)
      assert GoodBasePgFlow.children() == []
      refute GoodBasePgFlow.consumer?(@audio)
      assert GoodBasePgFlow.start_worker(FakeJob, workload: @audio) == :disabled
    end

    test "producer-only nodes keep the configured repo and inventory without an executor" do
      Application.put_env(:goodbase, PgFlow, repo: GoodBase.Repo, jobs: [CoreJob])
      Application.put_env(:goodbase, GoodBasePgFlow, repo: OtherRepo)
      Application.put_env(:goodbase, :extra_pgflow_jobs, audio: Encode)

      for keys <- [[], [:web]] do
        Application.put_env(:goodbase, :selected_workloads, MapSet.new(keys))
        assert GoodBasePgFlow.enabled?()
        assert GoodBasePgFlow.children() == []
        assert Application.fetch_env!(:pgflow, :repo) == OtherRepo
        assert GoodBasePgFlow.runtime_opts()[:jobs] == [CoreJob, Encode]
        assert GoodBasePgFlow.start_worker(FakeJob) == :disabled
      end
    end

    test "only the selected groups contribute jobs and flows to the shared executor" do
      Application.put_env(:goodbase, PgFlow,
        repo: GoodBase.Repo,
        jobs: [CoreJob],
        flows: [CoreFlow]
      )

      Application.put_env(:goodbase, GoodBasePgFlow,
        jobs: [UserJob],
        flows: [UserFlow],
        max_concurrency: 5
      )

      Application.put_env(:goodbase, :extra_pgflow_jobs,
        audio: Encode,
        images: Resize,
        extra: Extra
      )

      Application.put_env(:goodbase, :extra_pgflow_flows,
        audio: [ProcessAudio],
        images: ProcessImage
      )

      assert [{PgFlow, core}] = GoodBasePgFlow.children()
      assert core[:jobs] == [CoreJob, Extra, UserJob]
      assert core[:flows] == [CoreFlow, UserFlow]
      assert GoodBasePgFlow.start_worker(FakeJob, workload: @audio) == :disabled

      Application.put_env(:goodbase, :selected_workloads, MapSet.new([@audio]))
      assert [{PgFlow, audio}] = GoodBasePgFlow.children()
      assert audio[:jobs] == [Encode]
      assert audio[:flows] == [ProcessAudio]
      assert audio[:max_concurrency] == 5

      Application.put_env(:goodbase, :selected_workloads, MapSet.new([@core, @audio, :images]))
      assert GoodBasePgFlow.children() == [{PgFlow, GoodBasePgFlow.runtime_opts()}]
      assert GoodBasePgFlow.runtime_opts()[:jobs] == [CoreJob, Encode, Resize, Extra, UserJob]
    end

    test "a dynamic-only consumer starts an empty executor and forwards only worker options" do
      Application.put_env(:goodbase, PgFlow, repo: GoodBase.Repo, jobs: [CoreJob])
      Application.put_env(:goodbase, :selected_workloads, MapSet.new([:images, :web]))
      assert [{PgFlow, opts}] = GoodBasePgFlow.children()
      assert opts[:jobs] == []
      assert opts[:flows] == []
      assert GoodBasePgFlow.start_worker(FakeJob) == :disabled
      assert GoodBasePgFlow.start_worker(FakeJob, workload: :web) == :disabled

      pid = self()
      expect(PgFlow, :start_worker, fn FakeJob, [max_concurrency: 2] -> {:ok, pid} end)

      assert {:ok, ^pid} =
               GoodBasePgFlow.start_worker(FakeJob, workload: :images, max_concurrency: 2)
    end
  end

  describe "start_worker/2" do
    test "returns :disabled when PgFlow is disabled" do
      assert GoodBasePgFlow.start_worker(FakeJob) == :disabled
    end

    test "starts worker and wires NOTIFY trigger and listener when signal_strategy is :notify" do
      worker_pid = self()

      Application.put_env(:goodbase, PgFlow,
        repo: GoodBase.Repo,
        jobs: [],
        flows: [],
        signal_strategy: :notify,
        notify_throttle_ms: 500,
        notify_trigger: :deferred
      )

      expect(PgFlow, :start_worker, fn FakeJob, [max_concurrency: 4] ->
        {:ok, worker_pid}
      end)

      expect(Pgmq, :enable_notify_insert, fn GoodBase.Repo, "fake_job", 500, trigger: :deferred ->
        :ok
      end)

      expect(Notify, :register_worker, fn "Fake_Job", ^worker_pid ->
        :ok
      end)

      assert {:ok, ^worker_pid} = GoodBasePgFlow.start_worker(FakeJob, max_concurrency: 4)
    end

    test "normalizes {:error, {:already_started, pid}} to {:ok, pid}" do
      worker_pid = self()

      Application.put_env(:goodbase, PgFlow,
        repo: GoodBase.Repo,
        jobs: [],
        flows: [],
        signal_strategy: :polling
      )

      expect(PgFlow, :start_worker, fn FakeJob, [] ->
        {:error, {:already_started, worker_pid}}
      end)

      assert {:ok, ^worker_pid} = GoodBasePgFlow.start_worker(FakeJob)
    end

    test "respects GoodBase.PgFlow signal_strategy override by skipping NOTIFY wiring" do
      worker_pid = self()

      Application.put_env(:goodbase, PgFlow,
        repo: GoodBase.Repo,
        jobs: [],
        flows: [],
        signal_strategy: :notify
      )

      Application.put_env(:goodbase, GoodBasePgFlow, signal_strategy: :polling)

      expect(PgFlow, :start_worker, fn FakeJob, [] -> {:ok, worker_pid} end)
      reject(&Pgmq.enable_notify_insert/4)
      reject(&Notify.register_worker/2)

      assert {:ok, ^worker_pid} = GoodBasePgFlow.start_worker(FakeJob)
    end

    test "retries listener registration for a worker already started before a listener failure" do
      pid = self()
      Application.put_env(:goodbase, PgFlow, repo: GoodBase.Repo, signal_strategy: :notify)

      expect(PgFlow, :start_worker, 2, fn FakeJob, [] -> {:ok, pid} end)
      expect(Pgmq, :enable_notify_insert, 2, fn GoodBase.Repo, "fake_job", _, _ -> :ok end)
      expect(Notify, :register_worker, fn "Fake_Job", ^pid -> {:error, :disconnected} end)
      expect(Notify, :register_worker, fn "Fake_Job", ^pid -> :ok end)

      assert {:error, :disconnected} = GoodBasePgFlow.start_worker(FakeJob)
      assert {:ok, ^pid} = GoodBasePgFlow.start_worker(FakeJob)
    end

    test "propagates errors from PgFlow.start_worker/2 and Pgmq.enable_notify_insert/4" do
      worker_pid = self()

      Application.put_env(:goodbase, PgFlow,
        repo: GoodBase.Repo,
        jobs: [],
        flows: [],
        signal_strategy: :notify
      )

      expect(PgFlow, :start_worker, fn FakeJob, [] -> {:error, :boom} end)
      assert {:error, :boom} = GoodBasePgFlow.start_worker(FakeJob)

      expect(PgFlow, :start_worker, fn FakeJob, [] -> {:ok, worker_pid} end)

      expect(Pgmq, :enable_notify_insert, fn GoodBase.Repo, "fake_job", _, _ ->
        {:error, :pg_down}
      end)

      reject(&Notify.register_worker/2)

      assert {:error, :pg_down} = GoodBasePgFlow.start_worker(FakeJob)
    end
  end
end
