defmodule GoodBase.DebugLog.WriterTest do
  use GoodBase.DataCase, async: false

  import GoodBase.DebugLogFixtures

  import GoodBase.AccountsFixtures

  alias GoodBase.DebugLog
  alias GoodBase.DebugLog.{EchoHandler, Entry, RaisingHandler, Writer}

  @dropped [:goodbase, :debug_log, :dropped]
  @write_failed [:goodbase, :debug_log, :write_failed]

  setup :isolate_registry

  @doc false
  def forward(event, measurements, metadata, {pid, tag}) do
    send(pid, {tag, measurements, metadata})
    _ = event
  end

  defp watch(event, tag) do
    id = {__MODULE__, make_ref()}
    :ok = :telemetry.attach(id, event, &__MODULE__.forward/4, {self(), tag})
    on_exit(fn -> :telemetry.detach(id) end)
  end

  defp start_writer(opts \\ []) do
    start_supervised!({Writer, Keyword.merge([name: :test_writer, capacity: 2], opts)})
  end

  test "a captured event is stored" do
    account = account_fixture()
    :ok = DebugLog.register(capture: [[:t, :writer, :stop]])
    start_writer()

    :telemetry.execute([:t, :writer, :stop], %{duration: 5}, %{
      account_id: account.id,
      token: "s3cret"
    })

    :ok = Writer.flush(:test_writer)

    assert [%Entry{event: "t.writer.stop", level: "info", data: data} = entry] = Repo.all(Entry)
    assert data["metadata"]["token"] == "[REDACTED]"
    assert data["measurements"]["duration"] == 5
    assert entry.account_id == account.id
    assert %DateTime{} = entry.inserted_at
    assert Writer.pending(:test_writer) == 0
  end

  test "a handler module's projection is stored" do
    :ok = DebugLog.register(handlers: [EchoHandler])
    start_writer()

    :telemetry.execute([:t, :echo], %{}, %{result: {:ok, %{level: :warning, data: %{a: 1}}}})
    :ok = Writer.flush(:test_writer)

    assert [%Entry{event: "t.echo", level: "warning", data: %{"a" => 1}}] = Repo.all(Entry)
  end

  test "a raising handler drops with :invalid and stays attached" do
    watch(@dropped, :dropped)
    :ok = DebugLog.register(handlers: [RaisingHandler])
    start_writer()

    :telemetry.execute([:t, :raise], %{}, %{})
    assert_receive {:dropped, %{count: 1}, %{reason: :invalid, event: "t.raise"}}

    :telemetry.execute([:t, :raise], %{}, %{})
    assert_receive {:dropped, _, %{reason: :invalid}}
  end

  test "a handler's own error code is the drop reason, and :ignore drops nothing" do
    watch(@dropped, :dropped)
    :ok = DebugLog.register(handlers: [EchoHandler])
    start_writer()

    :telemetry.execute([:t, :echo], %{}, %{result: {:error, :not_interesting}})
    assert_receive {:dropped, %{count: 1}, %{reason: :not_interesting, event: "t.echo"}}

    :telemetry.execute([:t, :echo], %{}, %{result: :ignore})
    :ok = Writer.flush(:test_writer)
    refute_received {:dropped, _, _}
    assert Repo.all(Entry) == []
  end

  test "admission beyond capacity drops with :saturated" do
    watch(@dropped, :dropped)
    :ok = DebugLog.register(capture: [[:t, :busy]])
    writer = start_writer()

    :ok = :sys.suspend(writer)
    for n <- 1..3, do: :telemetry.execute([:t, :busy], %{n: n}, %{})

    assert_receive {:dropped, %{count: 1}, %{reason: :saturated, event: "t.busy"}}
    refute_received {:dropped, _, _}
    assert Writer.pending(:test_writer) == 2

    :ok = :sys.resume(writer)
    :ok = Writer.flush(:test_writer)

    assert Repo.aggregate(Entry, :count) == 2
    assert Writer.pending(:test_writer) == 0
  end

  test "a failed insert counts as write_failed and frees its slot" do
    watch(@write_failed, :write_failed)
    :ok = DebugLog.register(handlers: [EchoHandler])
    start_writer()
    projection = {:ok, %{id: Ecto.UUID.generate(), data: %{}}}

    :telemetry.execute([:t, :echo], %{}, %{result: projection})
    :telemetry.execute([:t, :echo], %{}, %{result: projection})
    :ok = Writer.flush(:test_writer)

    assert_received {:write_failed, %{count: 1}, %{reason: :error, event: "t.echo"}}
    assert Repo.aggregate(Entry, :count) == 1
    assert Writer.pending(:test_writer) == 0
  end

  test "a restart reattaches each event once" do
    :ok = DebugLog.register(capture: [[:t, :restart]])
    start_writer()
    :ok = stop_supervised(Writer)
    start_writer()

    assert length(:telemetry.list_handlers([:t, :restart])) == 1

    :telemetry.execute([:t, :restart], %{}, %{})
    :ok = Writer.flush(:test_writer)

    assert Repo.aggregate(Entry, :count) == 1
  end

  test "register/1 while running attaches immediately" do
    start_writer(name: Writer)
    assert :telemetry.list_handlers([:t, :late]) == []

    :ok = DebugLog.register(capture: [[:t, :late]])
    :telemetry.execute([:t, :late], %{}, %{})
    :ok = Writer.flush(Writer)

    assert [%Entry{event: "t.late"}] = Repo.all(Entry)
  end

  test "with the debug log disabled nothing is attached and register/1 still succeeds" do
    assert DebugLog.Supervisor.init([]) == :ignore
    assert DebugLog.register(capture: [[:t, :off]]) == :ok
    assert :telemetry.list_handlers([:t, :off]) == []
    assert :telemetry.execute([:t, :off], %{}, %{}) == :ok
  end

  test "the emitter never sees an error after the writer stops" do
    :ok = DebugLog.register(capture: [[:t, :gone]])
    start_writer()
    :ok = stop_supervised(Writer)

    assert :telemetry.execute([:t, :gone], %{}, %{}) == :ok
    assert :telemetry.list_handlers([:t, :gone]) == []
  end

  test "a handler left behind by a killed writer drops with :unavailable" do
    watch(@dropped, :dropped)
    :ok = DebugLog.register(capture: [[:t, :killed]])
    writer = start_supervised!({Writer, name: :test_writer, capacity: 2}, restart: :temporary)

    ref = Process.monitor(writer)
    Process.exit(writer, :kill)
    assert_receive {:DOWN, ^ref, :process, ^writer, :killed}

    on_exit(fn ->
      Enum.each(:telemetry.list_handlers([:t, :killed]), &:telemetry.detach(&1.id))
    end)

    assert :telemetry.execute([:t, :killed], %{}, %{}) == :ok
    assert_receive {:dropped, %{count: 1}, %{reason: :unavailable, event: "t.killed"}}
    assert length(:telemetry.list_handlers([:t, :killed])) == 1
  end

  test "entries still queued at shutdown count as write_failed with :shutdown" do
    watch(@write_failed, :write_failed)
    :ok = DebugLog.register(capture: [[:t, :queued]])
    writer = start_supervised!({Writer, name: :test_writer, capacity: 2}, restart: :temporary)

    # A suspended process still handles system messages, so the write is
    # certain to be in the queue when the writer terminates.
    :ok = :sys.suspend(writer)
    :telemetry.execute([:t, :queued], %{}, %{})
    ref = Process.monitor(writer)
    :ok = :sys.terminate(writer, :shutdown)
    assert_receive {:DOWN, ^ref, :process, ^writer, :shutdown}

    assert_received {:write_failed, %{count: 1}, %{reason: :shutdown, event: "t.queued"}}
    assert Repo.aggregate(Entry, :count) == 0
    assert :telemetry.list_handlers([:t, :queued]) == []
  end

  test "the supervisor starts a writer and validates settings" do
    original = Application.get_env(:goodbase, GoodBase.DebugLog)
    on_exit(fn -> Application.put_env(:goodbase, GoodBase.DebugLog, original) end)

    Application.put_env(:goodbase, GoodBase.DebugLog, enabled: true)
    assert {:ok, {_flags, [_writer, _retention]}} = DebugLog.Supervisor.init([])

    Application.put_env(:goodbase, GoodBase.DebugLog, enabled: true, capacity: 0)
    assert_raise ArgumentError, ~r/capacity/, fn -> DebugLog.Supervisor.init([]) end
  end

  test "the writer hides queued payloads from status reports" do
    writer = start_writer()
    {:status, _pid, _module, items} = :sys.get_status(writer)
    refute inspect(items) =~ "capacity"
  end
end
