defmodule GoodBase.CacheTest do
  use ExUnit.Case, async: true

  alias GoodBase.Cache
  alias Nebulex.Event.CacheEntryEvent

  defp start_dynamic_cache! do
    name = Module.concat(__MODULE__, :"Cache#{System.unique_integer([:positive])}")
    start_supervised!({Cache, name: name, bypass_mode: false})
    {name, Module.concat(name, Primary)}
  end

  describe "default test instance" do
    test "runs in bypass mode so async tests do not share cached entries" do
      assert Cache.config()[:bypass_mode] == true

      key = {:bypass_check, make_ref()}
      assert :ok = Cache.put!(key, :stored)
      assert Cache.get!(key) == nil

      calls = :counters.new(1, [])

      loader = fn ->
        :counters.add(calls, 1, 1)
        :loaded
      end

      assert Cache.read_through(key, loader) == :loaded
      assert Cache.read_through(key, loader) == :loaded
      assert :counters.get(calls, 1) == 2
    end
  end

  describe "read_through/3" do
    test "caches values including nil and only invokes loader once" do
      {cache, _primary} = start_dynamic_cache!()
      calls = :counters.new(1, [])

      Cache.with_dynamic_cache(cache, fn ->
        value_loader = fn ->
          :counters.add(calls, 1, 1)
          {:ok, 42}
        end

        assert Cache.read_through(:answer, value_loader, ttl: :timer.minutes(1)) == {:ok, 42}
        assert Cache.read_through(:answer, value_loader, ttl: :timer.minutes(1)) == {:ok, 42}
        assert :counters.get(calls, 1) == 1

        nil_loader = fn ->
          :counters.add(calls, 1, 1)
          nil
        end

        assert Cache.read_through(:empty, nil_loader, ttl: :timer.minutes(1)) == nil
        assert Cache.read_through(:empty, nil_loader, ttl: :timer.minutes(1)) == nil
        assert :counters.get(calls, 1) == 2
      end)
    end
  end

  describe "stream_hash/1" do
    test "discards local expirations and non-broadcast read fills" do
      expired =
        CacheEntryEvent.expired(
          cache: Cache,
          pid: self(),
          target: {:key, :a},
          command: :fetch,
          metadata: %{partitions: 4, extra_metadata: %{}}
        )

      assert Cache.stream_hash(expired) == :none

      local_fill =
        CacheEntryEvent.inserted(
          cache: Cache,
          pid: self(),
          target: {:key, :a},
          command: :put,
          metadata: %{partitions: 4, extra_metadata: %{broadcast: false}}
        )

      assert Cache.stream_hash(local_fill) == :none
    end

    test "routes mutations for the same target to the same partition" do
      put_event =
        CacheEntryEvent.inserted(
          cache: Cache,
          pid: self(),
          target: {:key, :same_key},
          command: :put,
          metadata: %{partitions: 8, extra_metadata: %{}}
        )

      delete_event =
        CacheEntryEvent.deleted(
          cache: Cache,
          pid: self(),
          target: {:key, :same_key},
          command: :delete,
          metadata: %{partitions: 8, extra_metadata: %{}}
        )

      partition = Cache.stream_hash(put_event)
      assert partition in 0..7
      assert Cache.stream_hash(delete_event) == partition
    end
  end

  describe "coherent PubSub invalidation" do
    test "read_through does not broadcast, while put! and delete! do" do
      {cache, primary} = start_dynamic_cache!()
      :ok = Cache.__primary__().subscribe!(primary, partition: 0)

      # Run writes from another process because Coherent uses :broadcast_from.
      task =
        Task.async(fn ->
          Cache.with_dynamic_cache(cache, fn ->
            assert Cache.read_through(:local_only, fn -> :v1 end, ttl: :timer.minutes(1)) == :v1
            assert :ok = Cache.put!(:updated_key, :v2)
            assert :ok = Cache.delete!(:never_cached_locally)
          end)
        end)

      Task.await(task)

      assert_receive %CacheEntryEvent{
        type: :inserted,
        target: {:key, :updated_key}
      }

      assert_receive %CacheEntryEvent{
        type: :deleted,
        target: {:key, :never_cached_locally}
      }

      refute_received %CacheEntryEvent{target: {:key, :local_only}}
    end
  end
end
