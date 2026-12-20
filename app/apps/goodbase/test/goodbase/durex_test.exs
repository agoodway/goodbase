defmodule GoodBase.DurexTest do
  use GoodBase.DataCase, async: false

  @moduletag :durex

  alias Durex.Store.Postgres.Migration
  alias GoodBase.Durex, as: BaseDurex
  alias GoodBase.Durex.{PruneExpired, Store}

  defmodule CountingWorker do
    use GenServer

    use Durex,
      store: GoodBase.Durex.Store,
      interval: 60_000,
      ttl: 300,
      version: 1

    def start_link(opts) do
      GenServer.start_link(__MODULE__, opts)
    end

    def increment(pid), do: GenServer.call(pid, :increment)
    def count(pid), do: GenServer.call(pid, :count)
    def sync_now(pid), do: GenServer.call(pid, :sync_now)

    @impl true
    def init(opts) do
      Process.flag(:trap_exit, true)
      id = Keyword.fetch!(opts, :id)
      state = Durex.start_sync(__MODULE__, %{id: id, count: 0})

      case Durex.maybe_restore(__MODULE__, state) do
        {:ok, nil} -> {:ok, state}
        {:ok, restored} -> {:ok, Map.merge(state, restored)}
      end
    end

    @impl true
    def handle_call(:increment, _from, state) do
      next = %{state | count: state.count + 1}
      {:reply, next.count, next}
    end

    def handle_call(:count, _from, state) do
      {:reply, state.count, state}
    end

    def handle_call(:sync_now, _from, state) do
      Durex.checkpoint(__MODULE__, state)
      {:reply, :ok, state}
    end

    @impl true
    def terminate(_reason, state) do
      Durex.checkpoint(__MODULE__, state)
    end

    @impl Durex
    def serialize(state), do: %{count: state.count}

    @impl Durex
    def deserialize(%{"count" => count}), do: %{count: count}

    @impl Durex
    def checkpoint_key(%{id: id}), do: id
  end

  defmodule FakeStore do
    @behaviour Durex.Store

    @impl true
    def write(key, payload, opts) do
      send(Process.whereis(:durex_fake_store_test), {:write, key, payload, opts})
      :ok
    end

    @impl true
    def read(key) do
      send(Process.whereis(:durex_fake_store_test), {:read, key})
      {:ok, ~s({"v":1,"d":{"count":42}})}
    end

    @impl true
    def delete(key) do
      send(Process.whereis(:durex_fake_store_test), {:delete, key})
      :ok
    end
  end

  defp put_goodbase_durex_config(overrides) do
    original = Application.get_env(:goodbase, BaseDurex)
    merged = Keyword.merge(original || [], overrides)
    Application.put_env(:goodbase, BaseDurex, merged)

    on_exit(fn ->
      if is_nil(original) do
        Application.delete_env(:goodbase, BaseDurex)
      else
        Application.put_env(:goodbase, BaseDurex, original)
      end
    end)
  end

  describe "configuration and helpers" do
    test "defaults to enabled with Durex.Store.Postgres on GoodBase.Repo" do
      assert BaseDurex.enabled?()
      assert BaseDurex.store() == Durex.Store.Postgres
      assert Application.get_env(:durex, :app_name) == :goodbase

      pg_config = Application.get_env(:durex, Durex.Store.Postgres, [])
      assert Keyword.get(pg_config, :repo) == GoodBase.Repo
      assert Keyword.get(pg_config, :prefix) == "durex"
    end

    test "events/0 exposes all Durex telemetry event names" do
      events = BaseDurex.events()

      assert [:durex, :checkpoint, :write] in events
      assert [:durex, :checkpoint, :write_failed] in events
      assert [:durex, :checkpoint, :skipped] in events
      assert [:durex, :restore, :ok] in events
      assert [:durex, :restore, :failed] in events
    end
  end

  describe "GoodBase.Durex.Store" do
    test "reads, writes, expires, and deletes checkpoints in PostgreSQL" do
      key = "test:pg:#{System.unique_integer([:positive])}"

      assert {:ok, nil} = Store.read(key)
      assert :ok = Store.write(key, "payload-1", ttl: 60)
      assert {:ok, "payload-1"} = Store.read(key)

      assert :ok = Store.write(key, "payload-2")
      assert {:ok, "payload-2"} = Store.read(key)

      assert :ok = Store.delete(key)
      assert {:ok, nil} = Store.read(key)
    end

    test "applies the v2 partial expires_at index migration on durex.checkpoints" do
      assert Migration.current_version() == 2

      %{rows: rows} =
        Repo.query!(
          """
          SELECT indexdef
          FROM pg_indexes
          WHERE schemaname = 'durex'
            AND tablename = 'checkpoints'
            AND indexname = 'checkpoints_expires_at_idx'
          """,
          []
        )

      assert [[indexdef]] = rows
      assert indexdef =~ "WHERE (expires_at IS NOT NULL)"
    end

    test "no-ops when enabled: false" do
      key = "test:disabled:#{System.unique_integer([:positive])}"
      assert :ok = Store.write(key, "persisted", ttl: 60)

      put_goodbase_durex_config(enabled: false)
      refute BaseDurex.enabled?()

      assert :ok = Store.write(key, "ignored", ttl: 60)
      assert {:ok, nil} = Store.read(key)
      assert :ok = Store.delete(key)

      # Re-enable and verify the underlying row was untouched while disabled.
      Application.put_env(:goodbase, BaseDurex, enabled: true, store: Durex.Store.Postgres)
      assert {:ok, "persisted"} = Store.read(key)
    end

    test "delegates to a custom configured store module" do
      Process.register(self(), :durex_fake_store_test)
      put_goodbase_durex_config(store: FakeStore)

      assert BaseDurex.store() == FakeStore
      assert :ok = Store.write("custom-key", "bytes", ttl: 10)
      assert_received {:write, "custom-key", "bytes", [ttl: 10]}

      assert {:ok, ~s({"v":1,"d":{"count":42}})} = Store.read("custom-key")
      assert_received {:read, "custom-key"}

      assert :ok = Store.delete("custom-key")
      assert_received {:delete, "custom-key"}
    end
  end

  describe "GenServer crash recovery" do
    test "checkpoints state on terminate and restores it on restart" do
      id = "worker-#{System.unique_integer([:positive])}"

      {:ok, pid1} = CountingWorker.start_link(id: id)
      assert CountingWorker.increment(pid1) == 1
      assert CountingWorker.increment(pid1) == 2

      ref = Process.monitor(pid1)
      GenServer.stop(pid1, :normal)
      assert_receive {:DOWN, ^ref, :process, ^pid1, :normal}

      {:ok, pid2} = CountingWorker.start_link(id: id)
      assert CountingWorker.count(pid2) == 2
      assert CountingWorker.increment(pid2) == 3

      GenServer.stop(pid2, :normal)
    end
  end

  describe "PruneExpired" do
    test "deletes expired rows while preserving unexpired and non-expiring rows" do
      expired_key = "test:prune:expired:#{System.unique_integer([:positive])}"
      active_key = "test:prune:active:#{System.unique_integer([:positive])}"
      permanent_key = "test:prune:permanent:#{System.unique_integer([:positive])}"

      assert :ok = Store.write(expired_key, "old", ttl: 60)
      assert :ok = Store.write(active_key, "fresh", ttl: 600)
      assert :ok = Store.write(permanent_key, "forever", [])

      Repo.query!(
        "UPDATE durex.checkpoints SET expires_at = now() - interval '5 seconds' WHERE key = $1",
        [expired_key]
      )

      assert %{"deleted" => 1} = PruneExpired.run()
      assert %{"deleted" => 0} = BaseDurex.prune_expired()

      assert %{rows: []} =
               Repo.query!("SELECT key FROM durex.checkpoints WHERE key = $1", [expired_key])

      assert {:ok, "fresh"} = Store.read(active_key)
      assert {:ok, "forever"} = Store.read(permanent_key)
    end

    test "skips pruning when GoodBase.Durex is disabled" do
      expired_key = "test:prune:disabled:#{System.unique_integer([:positive])}"
      assert :ok = Store.write(expired_key, "old", ttl: 60)

      Repo.query!(
        "UPDATE durex.checkpoints SET expires_at = now() - interval '5 seconds' WHERE key = $1",
        [expired_key]
      )

      put_goodbase_durex_config(enabled: false)
      assert %{"deleted" => 0} = PruneExpired.run()

      assert %{rows: [[^expired_key]]} =
               Repo.query!("SELECT key FROM durex.checkpoints WHERE key = $1", [expired_key])
    end
  end
end
