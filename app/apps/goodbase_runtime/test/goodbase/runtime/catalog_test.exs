defmodule GoodBase.Runtime.CatalogTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias GoodBase.Runtime.Catalog
  alias GoodBase.Runtime.Contract.{Coverage, Inspection}
  alias GoodBase.Settings.Cache

  @ref "pr_85a67376ab03403a9b9a91ef115f2484"
  @secret "secret-canary-394"
  @descriptor %{key: "counter", metrics: %{ready: :boolean, elapsed: :milliseconds}}
  @running %{status: :running, pid: nil, metrics: %{ready: true, elapsed: 1}}

  defmodule Probe do
    @behaviour GoodBase.Runtime.Provider

    @impl true
    def components, do: Agent.get(__MODULE__, & &1.components).()

    @impl true
    def snapshot(key, ctx), do: Agent.get(__MODULE__, & &1.snapshot).(key, ctx)
  end

  defmodule Incomplete do
    def components, do: []
  end

  setup do
    initial = %{components: fn -> [@descriptor] end, snapshot: fn _, _ -> {:ok, @running} end}

    start_supervised!(%{
      id: Probe,
      start: {Agent, :start_link, [fn -> initial end, [name: Probe]]}
    })

    :ok
  end

  test "the default handler lists six built-ins and projects real cache aggregates only" do
    start_supervised!({Catalog, providers: [], extra_providers: []})
    assert Catalog.count() == 6
    assert {:ok, data, []} = Catalog.handle(context(), "components", %{})
    assert Inspection.valid?("components", data)
    assert data["returned"] == 6
    assert data["total"] == 6

    assert Enum.map(data["components"], & &1["id"]) ==
             ~w(core.debug_log core.repo core.settings_cache core.supervisor web.endpoint web.supervisor)

    key = "runtime:catalog_test_canary"
    assert :error = Cache.fetch(key)
    on_exit(fn -> Cache.delete(key) end)
    :ok = Cache.put(key, @secret)
    assert {:ok, @secret} = Cache.fetch(key)
    assert %{running?: true, entry_count: count, memory_bytes: bytes} = Cache.info()
    cache = Process.whereis(Cache)
    ctx = context(fn ^cache -> {:ok, @ref} end)
    assert {:ok, row, []} = Catalog.handle(ctx, "component", %{"id" => "core.settings_cache"})

    assert row == %{
             "id" => "core.settings_cache",
             "status" => "running",
             "process_id" => @ref,
             "metrics" => %{"entry_count" => count, "memory_bytes" => bytes}
           }

    refute Jason.encode!(row) =~ @secret
    assert Inspection.valid?("component", row)
  end

  test "presence follows only fixed local registrations, including optional DebugLog" do
    server = catalog()

    for {id, name} <- [
          {"core.supervisor", GoodBase.Supervisor},
          {"web.supervisor", GoodBaseWeb.Supervisor},
          {"core.repo", GoodBase.Repo},
          {"web.endpoint", GoodBaseWeb.Endpoint},
          {"core.debug_log", GoodBase.DebugLog.Supervisor}
        ] do
      pid = Process.whereis(name)
      assert {:ok, row, []} = detail(server, id, context(fn ^pid -> {:ok, @ref} end))
      assert row["metrics"] == %{}
      assert row["status"] == if(pid, do: "running", else: "stopped")
      assert row["process_id"] == if(pid, do: @ref)
      assert Inspection.valid?("component", row)
    end
  end

  test "optional and product namespaces coexist and disabled optional entries are absent" do
    server =
      start_supervised!(
        {Catalog,
         name: __MODULE__, extra_providers: [extra: Probe, off: false], providers: [shop: Probe]}
      )

    assert Catalog.count(__MODULE__) == 8
    assert {:ok, %{"id" => "extra.counter"}, []} = detail(server, "extra.counter")
    assert {:ok, %{"id" => "shop.counter"}, []} = detail(server)
    assert {:error, :unknown_component} = detail(server, "off.counter")
  end

  test "boot rejects collisions, malformed registrations, missing callbacks and overflow" do
    for entries <- [
          [core: Probe],
          [web: Probe],
          [runtime: Probe],
          [shop: Probe, shop: Probe],
          [Bad: Probe],
          [{"bad", Probe}],
          [shop: Incomplete],
          [shop: Missing],
          [shop: GoodBase.Runtime.Providers.Core],
          [shop: %{}],
          [:malformed],
          [shop: Probe] ++ :improper,
          Enum.zip(~w(a b c d e f g h i j k l m n o)a, List.duplicate(Probe, 15))
        ] do
      assert_invalid(entries)
    end

    assert_invalid([shop: Probe], shop: Probe)
    assert_invalid([shop: Probe], core: Probe)
  end

  test "boot rejects invalid public schema and duplicate keys without exposing callbacks" do
    for rows <- [
          [@descriptor, @descriptor],
          [%{key: "bad.key", metrics: %{}}],
          [%{key: String.duplicate("a", 32), metrics: %{}}],
          [%{key: "a"}],
          [Map.put(@descriptor, :secret, @secret)],
          [%{@descriptor | metrics: %{latency: :float}}],
          [%{@descriptor | metrics: %{"string" => :count}}],
          [%{@descriptor | metrics: %{"bad-key": :bytes}}],
          [%{@descriptor | metrics: Map.new(~w(a b c d e f g h i j k l m)a, &{&1, :count})}],
          descriptors(59),
          nil
        ] do
      configure(:components, fn -> rows end)
      assert_invalid(shop: Probe)
    end

    log =
      capture_log(fn ->
        configure(:components, fn -> raise @secret end)
        assert_invalid(shop: Probe)
        configure(:components, fn -> Process.sleep(:infinity) end)
        assert_invalid(shop: Probe)
      end)

    refute log =~ @secret
  end

  test "the full catalog is cached, sorted and independent of snapshot callbacks" do
    parent = self()

    configure(:components, fn ->
      send(parent, :described)
      descriptors(58)
    end)

    configure(:snapshot, fn _, _ -> send(parent, :sampled) end)
    server = catalog()
    assert_receive :described
    assert Catalog.count(server) == 64
    assert {:ok, list, []} = Catalog.handle(context(), "components", %{}, server)
    assert Inspection.valid?("components", list)
    assert list["total"] == 64
    assert Enum.sort_by(list["components"], & &1["id"]) == list["components"]

    units = %{"ready" => "boolean", "elapsed" => "milliseconds"}
    assert %{"id" => "shop.c1", "metrics" => units} in list["components"]

    assert {:error, :unknown_component} = detail(server, "shop.missing")
    refute_received :described
    refute_received :sampled
  end

  test "unknown IDs stay binaries and never turn into provider calls" do
    server = catalog()
    assert {:error, :unknown_component} = detail(server, "shop.missing")
    ids = Enum.map(1..256, &"shop.unknown_#{&1}")

    for id <- ids do
      assert {:error, :unknown_component} = detail(server, id)
      assert_raise ArgumentError, fn -> String.to_existing_atom(id) end
    end
  end

  test "one bounded callback projects declared values and the injected reference" do
    owner = self()

    configure(:snapshot, fn "counter", %{deadline_ms: deadline} = ctx ->
      send(owner, {self(), deadline - System.monotonic_time(:millisecond), map_size(ctx)})
      send(owner, Process.info(self(), [:links, :max_heap_size]))
      {:ok, %{@running | pid: owner}}
    end)

    assert {:ok, row, []} =
             detail(catalog(), "shop.counter", context(fn ^owner -> {:ok, @ref} end))

    assert_receive {worker, remaining, 1}
    assert_receive links: [], max_heap_size: %{size: 1_000_000, kill: true, error_logger: false}
    assert remaining in 1..100
    refute worker == self()

    assert row == %{
             "id" => "shop.counter",
             "status" => "running",
             "process_id" => @ref,
             "metrics" => %{"ready" => true, "elapsed" => 1}
           }

    assert Inspection.valid?("component", row)
  end

  test "non-running statuses allow partial metrics, stopped never has a reference" do
    server = catalog()

    for status <- [:disabled, :stopped, :unknown] do
      snapshot({:ok, %{status: status, pid: nil, metrics: %{ready: false}}})
      assert {:ok, row, []} = detail(server)
      assert row["status"] == Atom.to_string(status)
      assert row["metrics"] == %{"ready" => false}
      assert is_nil(row["process_id"])
    end
  end

  test "invalid values, extras and nonlocal PIDs never reach the issuer or public output" do
    server = catalog()
    owner = self()
    ctx = context(fn _ -> send(owner, :issued) end)
    remote = :erlang.binary_to_term(<<131, 88, 119, 6, "a@host", 1::32, 0::32, 1::32>>)

    for result <- [
          Map.put(@running, :secret, @secret),
          Map.delete(@running, :pid),
          %{@running | status: @secret},
          %{@running | pid: remote},
          %{@running | pid: owner, status: :stopped},
          %{@running | pid: @secret},
          %{@running | metrics: %{}},
          %{@running | metrics: Map.put(@running.metrics, :other, @secret)},
          %{@running | metrics: %{ready: 1, elapsed: 1}},
          %{@running | metrics: %{ready: true, elapsed: -1}},
          %{@running | metrics: %{ready: true, elapsed: 9_007_199_254_740_992}},
          %{@running | metrics: %{ready: true, elapsed: 0.5}},
          %{@running | metrics: %{ready: false, elapsed: %{private: @secret}}},
          %{@running | metrics: String.duplicate(@secret, 100_000)}
        ] do
      snapshot({:ok, result})
      assert {:error, :invalid_projection} = detail(server, "shop.counter", ctx)
    end

    refute_received :issued
  end

  test "unavailable references retain the safe summary and a typed gap" do
    server = catalog()
    snapshot({:ok, %{@running | pid: self()}})

    for code <- [:process_gone, :reference_limit] do
      ctx = context(fn _ -> {:error, code} end)
      assert {:ok, %{"process_id" => nil}, gaps} = detail(server, "shop.counter", ctx)
      assert gaps == [%{"section" => "component", "count" => 1, "code" => Atom.to_string(code)}]
      assert {:ok, %{"complete" => false}} = Coverage.project("local_node", gaps)
    end

    assert {:error, :invalid_projection} =
             detail(server, "shop.counter", context(fn _ -> {:ok, @secret} end))
  end

  test "provider exceptions, exits, throws and undeclared errors are private" do
    server = catalog()

    log =
      capture_log(fn ->
        for failure <- [
              fn -> raise @secret end,
              fn -> exit(@secret) end,
              fn -> throw(@secret) end,
              fn -> Process.exit(self(), :kill) end
            ] do
          configure(:snapshot, fn _, _ -> failure.() end)
          assert {:error, :provider_failed} = detail(server)
        end

        snapshot({:error, @secret})
        assert {:error, :invalid_projection} = detail(server)
      end)

    refute log =~ @secret

    for code <- [:unsupported, :unavailable] do
      snapshot({:error, code})
      assert {:error, ^code} = detail(server)
    end
  end

  test "a hung snapshot cannot block listing, outlive the limit or poison later requests" do
    server = catalog()
    hang()
    task = Task.async(fn -> detail(server) end)
    assert_receive {:started, pid}, 500
    monitor = Process.monitor(pid)
    assert {:ok, _, []} = Catalog.handle(context(), "components", %{}, server)
    assert {:error, :timeout} = Task.await(task, 500)
    assert_receive {:DOWN, ^monitor, :process, ^pid, :killed}
    snapshot({:ok, @running})
    assert {:ok, _, []} = detail(server)
  end

  test "the caller deadline shortens the cap and an expired request starts no worker" do
    server = catalog()
    hang()

    assert {:error, :timeout} =
             detail(server, "shop.counter", %{
               context()
               | deadline_ms: System.monotonic_time(:millisecond)
             })

    refute_received {:started, _}

    owner = self()

    configure(:snapshot, fn _, %{deadline_ms: limit} ->
      send(owner, {:limit, limit})
      Process.sleep(:infinity)
    end)

    deadline = System.monotonic_time(:millisecond) + 80

    assert {:error, :timeout} =
             detail(server, "shop.counter", %{context() | deadline_ms: deadline})

    assert_receive {:limit, ^deadline}
  end

  test "cancelling the caller reaps the unlinked provider" do
    server = catalog()
    hang()
    caller = spawn(fn -> detail(server) end)
    assert_receive {:started, pid}, 500
    monitor = Process.monitor(pid)
    Process.exit(caller, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^pid, :killed}, 500
  end

  defp hang do
    owner = self()

    configure(:snapshot, fn _, _ ->
      send(owner, {:started, self()})
      Process.sleep(:infinity)
    end)
  end

  defp configure(key, fun), do: Agent.update(Probe, &Map.put(&1, key, fun))
  defp snapshot(result), do: configure(:snapshot, fn _, _ -> result end)
  defp descriptors(count), do: for(n <- 1..count, do: %{@descriptor | key: "c#{n}"})

  defp catalog do
    start_supervised!({Catalog, name: nil, extra_providers: [], providers: [shop: Probe]})
  end

  defp assert_invalid(providers, extras \\ []) do
    assert {:error, {:invalid_catalog, _child}} =
             start_supervised({Catalog, name: nil, providers: providers, extra_providers: extras})
  end

  defp context(identify \\ fn _ -> {:ok, @ref} end) do
    %{deadline_ms: System.monotonic_time(:millisecond) + 1000, identify: identify}
  end

  defp detail(server, id \\ "shop.counter", ctx \\ context()) do
    Catalog.handle(ctx, "component", %{"id" => id}, server)
  end
end
