defmodule GoodBase.DataMigration.CatalogTest do
  use ExUnit.Case, async: false
  alias GoodBase.DataMigration.{Catalog, Definition}

  defmodule Safe do
    use GoodBase.DataMigration, owner: "demo", version: 6, mode: :external, delivery: :lookup
    @impl true
    def confirmed_checkpoint(_, _), do: {:continue, 1, 1}
    @impl true
    def prepare_effect(_, _), do: :done
    @impl true
    def send_effect(_, _), do: :not_sent
    @impl true
    def lookup_effect(_, _), do: :not_sent
  end

  test "host registrations support opt-out and validated external delivery" do
    GoodBase.TestEnv.put_env_on_exit(:goodbase, :extra_data_migrations,
      enabled: {"demo", Safe},
      disabled: false
    )

    assert :ok = Catalog.validate!()
    assert [%{delivery: :lookup}] = Catalog.plan!(Catalog.sources())
  end

  test "rejects invalid bounds, triggers, checksums and backwards numeric checkpoints" do
    [first] = Catalog.plan!([{"demo", __MODULE__.First}])

    for {key, value} <- [
          batch_size: 0,
          attempt_limit: 0,
          version: -1,
          trigger: :unknown,
          checksum: nil
        ] do
      assert_raise ArgumentError, fn -> Definition.validate!(Map.put(first, key, value)) end
    end

    assert_raise ArgumentError, fn -> Definition.validate_batch!({:continue, 1, 1}, 2, 5) end
  end

  defmodule First do
    use GoodBase.DataMigration, owner: "demo", version: 1
    @impl true
    def run_batch(_, _, _), do: send(self(), :executed)
  end

  defmodule Second do
    use GoodBase.DataMigration,
      owner: "demo",
      version: 2,
      dependencies: [{"demo", 1}],
      trigger: :manual,
      batch_size: 100

    @impl true
    def run_batch(_, _, _), do: {:done, 0}
  end

  defmodule Change do
    use GoodBase.DataMigration, owner: "other", version: 1, policy: :on_change, mode: :reconcile
    @impl true
    def run_batch(_, _, _), do: {:done, 0}
  end

  defmodule Cycle do
    use GoodBase.DataMigration, owner: "demo", version: 3, dependencies: [{"demo", 3}]
    @impl true
    def run_batch(_, _, _), do: {:done, 0}
  end

  defmodule Early do
    use GoodBase.DataMigration,
      owner: "demo",
      version: 4,
      phase: :pre_deploy,
      dependencies: [{"demo", 1}]

    @impl true
    def run_batch(_, _, _), do: {:done, 0}
  end

  defmodule Unsafe do
    use GoodBase.DataMigration, owner: "demo", version: 5, mode: :external
    @impl true
    def prepare_effect(_, _), do: send(self(), :executed)
    @impl true
    def send_effect(_, _), do: send(self(), :executed)
    @impl true
    def lookup_effect(_, _), do: send(self(), :executed)
  end

  test "orders admitted sources and exposes bounded defaults and manual work" do
    sources = [{"demo", Second}, {"other", Change, %{}}, {"demo", First}]
    assert [a, b, c] = plan = Catalog.plan!(sources)
    for _ <- 1..10, do: assert(Catalog.plan!(Enum.shuffle(sources)) == plan)

    assert %{
             module: First,
             batch_size: 500,
             attempt_limit: 5,
             trigger: :automatic,
             mode: :database,
             policy: :once
           } = a

    assert %{module: Second, trigger: :manual, batch_size: 100} = b
    assert %{mode: :reconcile} = c
    refute_received :executed
  end

  test "fails closed before callbacks" do
    assert_raise ArgumentError, ~r/confirmed_checkpoint/, fn ->
      Definition.validate!(%{Unsafe.__data_migration__() | delivery: :lookup})
    end

    for {sources, reason} <- [
          {[{"demo", First}, {"demo", First}], ~r/duplicate/},
          {[{"demo", Second}], ~r/unknown/},
          {[{"demo", Cycle}], ~r/cycle/},
          {[{"demo", Early}, {"demo", First}], ~r/later/},
          {[{"wrong", First}], ~r/owner/},
          {[{"demo", Unsafe}], ~r/delivery/},
          {[{"other", Change}], ~r/desired/}
        ] do
      assert_raise ArgumentError, reason, fn -> Catalog.plan!(sources) end
    end

    refute_received :executed
  end

  test "checks durable identities and unresolved owners" do
    [a] = plan = Catalog.plan!([{"demo", First}])
    assert :ok = Catalog.validate_history!(plan, [a], ["demo"])

    assert_raise ArgumentError, ~r/checksum/, fn ->
      Catalog.validate_history!(plan, [%{a | checksum: "old"}], [])
    end

    assert_raise ArgumentError, ~r/unfinished/, fn ->
      Catalog.validate_history!([], [], ["demo"])
    end

    assert :ok = Catalog.validate_history!([], [], ["demo"], retired: ["demo"])
    assert :ok = Catalog.validate_history!(plan, [], ["old"], transferred: %{"old" => "demo"})
  end

  test "an active owner cannot strand an unfinished version" do
    [d] = Catalog.plan!([{"demo", First}])
    assert :ok = Catalog.validate_history!([d], [d], [{d.owner, d.version}])

    assert_raise ArgumentError, ~r/unfinished/, fn ->
      Catalog.validate_history!([%{d | version: d.version + 1}], [d], [{d.owner, d.version}])
    end
  end

  test "desired configuration is independent from code and canonical" do
    [a, b, c] =
      for value <- [%{"a" => 1, "b" => 2}, %{"a" => 2}, %{"b" => 2, "a" => 1}] do
        hd(Catalog.plan!([{"other", Change, value}]))
      end

    assert a == c
    assert a.checksum == b.checksum
    refute a.desired_digest == b.desired_digest
  end

  test "validates checkpoint progress and JSON cursor fidelity" do
    assert {:continue, %{"id" => 2}, 1} =
             Definition.validate_batch!({:continue, %{"id" => 2}, 1}, nil, 2)

    for cursor <- [1, nil, :atom, %{id: 2}, self()] do
      assert_raise ArgumentError, fn ->
        Definition.validate_batch!({:continue, cursor, 1}, 1, 2)
      end
    end

    assert_raise ArgumentError, fn -> Definition.validate_batch!({:done, 3}, nil, 2) end
  end

  @tag :tmp_dir
  test "source-free BEAM is portable and binds helpers, source and version", %{tmp_dir: dir} do
    a = compile_fixture(dir, "a", 1, "hello", 0, "\n")
    assert a == compile_fixture(dir, "b", 1, "hello", 0, "\r\n")
    refute a == compile_fixture(dir, "c", 1, "changed", 0, "\n")
    refute a == compile_fixture(dir, "d", 2, "hello", 0, "\n")
    refute a == compile_fixture(dir, "e", 1, "hello", 1, "\n")
    assert a =~ ~r/^[a-f0-9]{64}$/
  end

  defp compile_fixture(dir, path, version, helper, count, eol) do
    root = Path.join(dir, path)
    File.mkdir_p!(root)
    source = Path.join(root, "migration.ex")
    File.write!(Path.join(root, "input"), helper)

    code = """
    defmodule PortableFixture do
      use GoodBase.DataMigration, owner: "demo", version: #{version}, helpers: ["input"]
      @impl true
      def run_batch(_,_,_), do: {:done,#{count}}
    end
    """

    File.write!(source, String.replace(code, "\n", eol))
    [{mod, beam}] = Code.compile_file(source)
    File.rm_rf!(root)
    :code.purge(mod)
    :code.delete(mod)
    {:module, ^mod} = :code.load_binary(mod, ~c"packaged.beam", beam)
    [definition] = Catalog.plan!([{"demo", mod}])
    :code.purge(mod)
    :code.delete(mod)
    definition.checksum
  end
end
