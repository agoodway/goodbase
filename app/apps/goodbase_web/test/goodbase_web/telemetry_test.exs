defmodule GoodBaseWeb.TelemetryTest do
  use GoodBase.DataCase, async: false

  alias GoodBaseWeb.Telemetry

  defmodule Metrics do
    import Elixir.Telemetry.Metrics

    def metrics, do: [counter("my_app.import.stop.count"), sum("my_app.import.rows")]
  end

  defmodule NotMetrics do
    def metrics(_arg), do: []
  end

  defmodule OtherMetrics do
    def metrics, do: []
  end

  setup do
    original = Application.get_env(:goodbase_web, Telemetry)
    original_registered = Telemetry.registered_metrics()

    on_exit(fn ->
      Telemetry.reset_registered_metrics()
      Enum.each(original_registered, &Telemetry.register_metrics/1)

      if original,
        do: Application.put_env(:goodbase_web, Telemetry, original),
        else: Application.delete_env(:goodbase_web, Telemetry)
    end)
  end

  defp names(metrics), do: Enum.map(metrics, &Enum.join(&1.name, "."))

  describe "register_metrics/1" do
    test "concurrent writers preserve each owner's registration" do
      for operation <- [:register_metrics, :unregister_metrics] do
        tasks =
          for module <- [Metrics, OtherMetrics] do
            Task.async(fn ->
              receive do
                :go -> apply(Telemetry, operation, [module])
              end
            end)
          end

        Enum.each(tasks, &send(&1.pid, :go))
        assert [:ok, :ok] = Task.await_many(tasks)

        for module <- [Metrics, OtherMetrics] do
          assert module in Telemetry.registered_metrics() == (operation == :register_metrics)
        end
      end
    end

    test "adds a module's metrics to metrics/0" do
      refute "my_app.import.rows" in names(Telemetry.metrics())

      assert Telemetry.register_metrics(Metrics) == :ok

      assert "my_app.import.stop.count" in names(Telemetry.metrics())
      assert "my_app.import.rows" in names(Telemetry.metrics())
      assert "phoenix.endpoint.stop.duration" in names(Telemetry.metrics())
    end

    test "registering twice does not duplicate" do
      :ok = Telemetry.register_metrics(Metrics)
      once = Telemetry.metrics()
      :ok = Telemetry.register_metrics(Metrics)

      assert Telemetry.metrics() == once
      assert Enum.count(names(once), &(&1 == "my_app.import.rows")) == 1
    end

    test "raises for a module without metrics/0" do
      for bad <- [NotMetrics, No.Such.Module, "Metrics"] do
        assert_raise ArgumentError, ~r/metrics\/0/, fn -> Telemetry.register_metrics(bad) end
      end
    end
  end

  describe "the enabled flag" do
    test "is on by default" do
      Application.delete_env(:goodbase_web, Telemetry)
      assert Telemetry.enabled?()
    end

    test "when off, metrics/0 is empty and registrations are still accepted" do
      Application.put_env(:goodbase_web, Telemetry, enabled: false)

      refute Telemetry.enabled?()
      assert Telemetry.register_metrics(Metrics) == :ok
      assert Telemetry.metrics() == []
    end

    test "when off, the supervisor starts no poller" do
      Application.put_env(:goodbase_web, Telemetry, enabled: false)
      assert {:ok, {_flags, []}} = Telemetry.init(:ok)
    end

    test "when on, the supervisor starts the poller" do
      Application.put_env(:goodbase_web, Telemetry, enabled: true)
      assert {:ok, {_flags, [%{id: :telemetry_poller}]}} = Telemetry.init(:ok)
    end
  end

  test "unregister_metrics/1 removes only the specified owner or module safely" do
    assert :ok = Telemetry.unregister_metrics(:never_registered)
    assert :ok = Telemetry.register_metrics(Metrics, :owner_a)
    assert Metrics in Telemetry.registered_metrics()
    assert :ok = Telemetry.unregister_metrics(:owner_b)
    assert Metrics in Telemetry.registered_metrics()
    assert :ok = Telemetry.unregister_metrics(:owner_a)
    refute Metrics in Telemetry.registered_metrics()
  end

  test "the debug log's loss and retention metrics are included" do
    metrics = Map.new(Telemetry.metrics(), &{Enum.join(&1.name, "."), &1})

    assert %Elixir.Telemetry.Metrics.Counter{tags: [:reason]} =
             metrics["goodbase.debug_log.dropped.count"]

    assert %Elixir.Telemetry.Metrics.Counter{tags: [:reason]} =
             metrics["goodbase.debug_log.write_failed.count"]

    assert %Elixir.Telemetry.Metrics.Sum{} = metrics["goodbase.debug_log.retention.deleted"]

    assert %Elixir.Telemetry.Metrics.Counter{tags: [:bucket]} =
             metrics["goodbase.rate_limit.denied.count"]
  end

  describe "the Repo" do
    @doc false
    def forward(event, _measurements, _metadata, pid), do: send(pid, {:query_event, event})

    test "emits the query event the Repo metrics listen for" do
      id = {__MODULE__, make_ref()}
      :ok = :telemetry.attach(id, [:goodbase, :repo, :query], &__MODULE__.forward/4, self())
      on_exit(fn -> :telemetry.detach(id) end)

      GoodBase.Repo.query!("select 1")

      assert_received {:query_event, [:goodbase, :repo, :query]}
    end
  end

  describe "the Cache" do
    test "is configured with the goodbase prefix and exposes command metrics" do
      assert GoodBase.Cache.config()[:telemetry_prefix] == [:goodbase, :cache]

      metrics = Map.new(Telemetry.metrics(), &{Enum.join(&1.name, "."), &1})

      assert %Elixir.Telemetry.Metrics.Summary{tags: [:command]} =
               metrics["goodbase.cache.command.stop.duration"]

      assert %Elixir.Telemetry.Metrics.Counter{tags: [:command]} =
               metrics["goodbase.cache.command.exception.count"]
    end
  end
end
