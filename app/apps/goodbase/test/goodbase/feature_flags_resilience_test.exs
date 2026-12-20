defmodule GoodBase.FeatureFlagsResilienceTest do
  use GoodBase.DataCase, async: false

  import ExUnit.CaptureLog
  import GoodBase.AccountsFixtures

  alias Ecto.Adapters.SQL.Sandbox
  alias GoodBase.{Cache, FeatureFlags, Settings}
  alias GoodBase.FeatureFlags.Telemetry
  alias Nebulex.Event.CacheEntryEvent

  setup do
    cache = Module.concat(__MODULE__, :"ResilienceCache#{System.unique_integer([:positive])}")
    start_supervised!({Cache, name: cache, bypass_mode: false})

    prev_ff = Application.get_env(:goodbase, GoodBase.FeatureFlags)

    on_exit(fn ->
      case prev_ff do
        nil -> Application.delete_env(:goodbase, GoodBase.FeatureFlags)
        val -> Application.put_env(:goodbase, GoodBase.FeatureFlags, val)
      end

      for key <- [
            "cache:feature_flags_ttl_seconds",
            "cache:feature_flags_stale_ttl_seconds",
            "cache:feature_flags_fail_closed_on_error"
          ] do
        GoodBase.Settings.Cache.delete(key)
      end
    end)

    %{cache: cache, primary: Module.concat(cache, Primary)}
  end

  defp attach_load_error_telemetry do
    caller = self()
    handler_id = {__MODULE__, make_ref()}

    :ok =
      :telemetry.attach(
        handler_id,
        Telemetry.load_error_event(),
        fn event, measurements, metadata, pid ->
          send(pid, {:telemetry, event, measurements, metadata})
        end,
        caller
      )

    on_exit(fn -> :telemetry.detach(handler_id) end)
  end

  defp count_repo_queries(fun) do
    caller = self()
    counter = :counters.new(1, [])
    handler_id = {__MODULE__, make_ref()}

    :ok =
      :telemetry.attach(
        handler_id,
        [:goodbase, :repo, :query],
        fn _event, _measurements, _metadata, {pid, cnt} ->
          if self() == pid, do: :counters.add(cnt, 1, 1)
        end,
        {caller, counter}
      )

    try do
      result = fun.()
      {result, :counters.get(counter, 1)}
    after
      :telemetry.detach(handler_id)
    end
  end

  defp sample_snapshot(enabled) do
    %{
      enabled: enabled,
      rollout_type: :none,
      rollout_basis_points: nil,
      user_overrides: %{},
      account_overrides: %{},
      group_overrides: %{}
    }
  end

  describe "soft-TTL stale-while-error fallback and backoff" do
    test "fresh envelope serves from cache with 0 loader calls and 0 PubSub broadcasts", %{
      cache: cache,
      primary: primary
    } do
      :ok = Cache.__primary__().subscribe!(primary, partition: 0)
      calls = :counters.new(1, [])
      snapshot = sample_snapshot(true)

      loader = fn ->
        :counters.add(calls, 1, 1)
        snapshot
      end

      t_prime = 1_000
      t_fresh = t_prime + 1_000
      t_soft_expired = t_prime + :timer.seconds(500)

      Task.async(fn ->
        Cache.with_dynamic_cache(cache, fn ->
          assert FeatureFlags.fetch_flag("res_fresh", loader: loader, now_ms: t_prime) == snapshot
          assert :counters.get(calls, 1) == 1

          assert FeatureFlags.fetch_flag("res_fresh", loader: loader, now_ms: t_fresh) == snapshot
          assert :counters.get(calls, 1) == 1

          assert FeatureFlags.fetch_flag("res_fresh", loader: loader, now_ms: t_soft_expired) ==
                   snapshot

          assert :counters.get(calls, 1) == 2
        end)
      end)
      |> Task.await()

      refute_receive %CacheEntryEvent{target: {:key, {:feature_flag, :v1, "res_fresh"}}}, 50
    end

    test "serves stale snapshot on transient DBConnection.ConnectionError, emits telemetry, and honors backoff",
         %{cache: cache, primary: primary} do
      attach_load_error_telemetry()
      :ok = Cache.__primary__().subscribe!(primary, partition: 0)

      stale = sample_snapshot(true)
      refreshed = %{stale | enabled: false}
      calls = :counters.new(1, [])

      t_prime = 1_000
      t_soft_expired = t_prime + :timer.seconds(500)
      backoff_ms = 15_000
      t_within_backoff = t_soft_expired + 5_000
      t_after_backoff = t_soft_expired + backoff_ms + 5_000

      failing_loader = fn ->
        :counters.add(calls, 1, 1)
        raise DBConnection.ConnectionError, message: "connection refused"
      end

      log =
        capture_log(fn ->
          Task.async(fn ->
            Cache.with_dynamic_cache(cache, fn ->
              assert FeatureFlags.fetch_flag("res_stale",
                       loader: fn -> stale end,
                       now_ms: t_prime
                     ) == stale

              assert FeatureFlags.fetch_flag("res_stale",
                       loader: failing_loader,
                       now_ms: t_soft_expired,
                       backoff_ms: backoff_ms
                     ) == stale

              assert :counters.get(calls, 1) == 1

              assert FeatureFlags.fetch_flag("res_stale",
                       loader: failing_loader,
                       now_ms: t_within_backoff,
                       backoff_ms: backoff_ms
                     ) == stale

              assert :counters.get(calls, 1) == 1

              assert FeatureFlags.fetch_flag("res_stale",
                       loader: fn -> refreshed end,
                       now_ms: t_after_backoff
                     ) == refreshed
            end)
          end)
          |> Task.await()
        end)

      assert log =~ "serving stale cache"

      assert_received {:telemetry, [:goodbase, :feature_flags, :load, :error], %{duration: _},
                       %{
                         flag_name: "res_stale",
                         reason: %DBConnection.ConnectionError{},
                         stale_fallback?: true
                       }}

      refute_receive %CacheEntryEvent{target: {:key, {:feature_flag, :v1, "res_stale"}}}, 50
    end

    test "claims refresh lease before running loader so concurrent callers receive stale without piling on",
         %{cache: cache} do
      stale = sample_snapshot(true)
      refreshed = sample_snapshot(false)
      calls = :counters.new(1, [])
      parent = self()

      t_prime = 1_000
      t_soft_expired = t_prime + :timer.seconds(500)
      backoff_ms = 15_000

      Cache.with_dynamic_cache(cache, fn ->
        assert FeatureFlags.fetch_flag("res_lease", loader: fn -> stale end, now_ms: t_prime) ==
                 stale
      end)

      blocking_loader = fn ->
        :counters.add(calls, 1, 1)
        send(parent, {:loader_started, self()})

        receive do
          :continue -> refreshed
        end
      end

      refresh_task =
        Task.async(fn ->
          Cache.with_dynamic_cache(cache, fn ->
            FeatureFlags.fetch_flag("res_lease",
              loader: blocking_loader,
              now_ms: t_soft_expired,
              backoff_ms: backoff_ms
            )
          end)
        end)

      assert_receive {:loader_started, loader_pid}

      Cache.with_dynamic_cache(cache, fn ->
        assert FeatureFlags.fetch_flag("res_lease",
                 loader: fn ->
                   :counters.add(calls, 1, 1)
                   raise "concurrent caller should not hit loader"
                 end,
                 now_ms: t_soft_expired + 100,
                 backoff_ms: backoff_ms
               ) == stale
      end)

      send(loader_pid, :continue)
      assert Task.await(refresh_task) == refreshed
      assert :counters.get(calls, 1) == 1
    end

    test "does not serve stale when stale_ttl_seconds is 0 (including already-cached entries)", %{
      cache: cache
    } do
      scope = user_scope_fixture()
      stale = sample_snapshot(true)
      t_prime = 1_000
      t_soft_expired = t_prime + :timer.seconds(500)

      failing_loader = fn ->
        raise DBConnection.ConnectionError, message: "db down"
      end

      Cache.with_dynamic_cache(cache, fn ->
        assert FeatureFlags.fetch_flag("res_zero_stale",
                 loader: fn -> stale end,
                 now_ms: t_prime
               ) == stale

        assert :ok = Settings.put("cache:feature_flags_stale_ttl_seconds", "0", scope)

        assert_raise DBConnection.ConnectionError, fn ->
          FeatureFlags.fetch_flag("res_zero_stale",
            loader: failing_loader,
            now_ms: t_soft_expired
          )
        end

        assert FeatureFlags.fetch_flag("res_zero_stale_new",
                 loader: fn -> stale end,
                 now_ms: t_prime
               ) == stale

        assert_raise DBConnection.ConnectionError, fn ->
          FeatureFlags.fetch_flag("res_zero_stale_new",
            loader: failing_loader,
            now_ms: t_soft_expired
          )
        end
      end)
    end

    test "treats entries at or past hard_expires_at as cold misses instead of serving stale", %{
      cache: cache
    } do
      stale = sample_snapshot(true)
      t_prime = 1_000
      t_hard_expired = t_prime + :timer.seconds(4_500)

      Cache.with_dynamic_cache(cache, fn ->
        assert FeatureFlags.fetch_flag("res_hard_expired",
                 loader: fn -> stale end,
                 now_ms: t_prime
               ) == stale

        assert_raise DBConnection.ConnectionError, fn ->
          FeatureFlags.fetch_flag("res_hard_expired",
            loader: fn -> raise DBConnection.ConnectionError, message: "db down" end,
            now_ms: t_hard_expired
          )
        end
      end)
    end

    test "bypasses cache when cache:feature_flags_ttl_seconds is 0", %{cache: cache} do
      scope = user_scope_fixture()
      assert :ok = Settings.put("cache:feature_flags_ttl_seconds", "0", scope)

      calls = :counters.new(1, [])
      snapshot = sample_snapshot(true)

      loader = fn ->
        :counters.add(calls, 1, 1)
        snapshot
      end

      Cache.with_dynamic_cache(cache, fn ->
        assert FeatureFlags.fetch_flag("res_ttl_zero", loader: loader) == snapshot
        assert FeatureFlags.fetch_flag("res_ttl_zero", loader: loader) == snapshot
        assert :counters.get(calls, 1) == 2

        assert_raise DBConnection.ConnectionError, fn ->
          FeatureFlags.fetch_flag("res_ttl_zero",
            loader: fn -> raise DBConnection.ConnectionError, message: "db down" end
          )
        end

        assert :ok = Settings.put("cache:feature_flags_fail_closed_on_error", "true", scope)

        log =
          capture_log(fn ->
            assert FeatureFlags.fetch_flag("res_ttl_zero",
                     loader: fn -> raise DBConnection.ConnectionError, message: "db down" end
                   ) == :missing
          end)

        assert log =~ "failing closed"
      end)
    end

    test "does not swallow non-transient ArgumentError even when a stale entry exists", %{
      cache: cache
    } do
      attach_load_error_telemetry()
      stale = sample_snapshot(true)
      t_prime = 1_000
      t_soft_expired = t_prime + :timer.seconds(500)

      Cache.with_dynamic_cache(cache, fn ->
        assert FeatureFlags.fetch_flag("res_fatal", loader: fn -> stale end, now_ms: t_prime) ==
                 stale

        assert_raise ArgumentError, "bug in code", fn ->
          FeatureFlags.fetch_flag("res_fatal",
            loader: fn -> raise ArgumentError, "bug in code" end,
            now_ms: t_soft_expired
          )
        end

        assert_received {:telemetry, [:goodbase, :feature_flags, :load, :error], _,
                         %{flag_name: "res_fatal", stale_fallback?: false}}
      end)
    end

    test "explicit eviction removes stale value so it cannot be resurrected", %{cache: cache} do
      {:ok, flag} = FeatureFlags.create_flag(%{name: "res_evict", enabled: true})

      Cache.with_dynamic_cache(cache, fn ->
        assert FeatureFlags.enabled?(:res_evict)

        {:ok, _flag} = FeatureFlags.set_enabled(flag, false)

        assert_raise DBConnection.ConnectionError, fn ->
          FeatureFlags.fetch_flag("res_evict",
            loader: fn -> raise DBConnection.ConnectionError, message: "db down" end
          )
        end
      end)
    end

    test "cold miss transient error raises by default, fails closed with negative backoff when configured, and clears on eviction",
         %{cache: cache} do
      attach_load_error_telemetry()
      scope = user_scope_fixture()
      calls = :counters.new(1, [])

      t_cold = 10_000
      backoff_ms = 15_000
      t_within_backoff = t_cold + 5_000
      t_after_backoff = t_cold + backoff_ms + 5_000

      failing_loader = fn ->
        :counters.add(calls, 1, 1)
        raise DBConnection.ConnectionError, message: "db down"
      end

      Cache.with_dynamic_cache(cache, fn ->
        assert_raise DBConnection.ConnectionError, fn ->
          FeatureFlags.fetch_flag("res_cold",
            loader: failing_loader,
            now_ms: t_cold,
            backoff_ms: backoff_ms
          )
        end

        assert :counters.get(calls, 1) == 1

        assert_received {:telemetry, [:goodbase, :feature_flags, :load, :error], _,
                         %{flag_name: "res_cold", stale_fallback?: false}}

        assert :ok = Settings.put("cache:feature_flags_fail_closed_on_error", "true", scope)

        log =
          capture_log(fn ->
            assert FeatureFlags.fetch_flag("res_cold",
                     loader: failing_loader,
                     now_ms: t_cold,
                     backoff_ms: backoff_ms
                   ) == :missing
          end)

        assert log =~ "failing closed"
        assert :counters.get(calls, 1) == 2

        assert_received {:telemetry, [:goodbase, :feature_flags, :load, :error], _,
                         %{flag_name: "res_cold", stale_fallback?: false}}

        assert FeatureFlags.fetch_flag("res_cold",
                 loader: failing_loader,
                 now_ms: t_within_backoff,
                 backoff_ms: backoff_ms
               ) == :missing

        assert :counters.get(calls, 1) == 2

        recovered = sample_snapshot(true)

        assert FeatureFlags.fetch_flag("res_cold",
                 loader: fn ->
                   :counters.add(calls, 1, 1)
                   recovered
                 end,
                 now_ms: t_after_backoff,
                 backoff_ms: backoff_ms
               ) == recovered

        assert :counters.get(calls, 1) == 3

        {:ok, flag} = FeatureFlags.create_flag(%{name: "res_cold_evict", enabled: true})
        evict_calls = :counters.new(1, [])

        capture_log(fn ->
          assert FeatureFlags.fetch_flag("res_cold_evict",
                   loader: fn ->
                     :counters.add(evict_calls, 1, 1)
                     raise DBConnection.ConnectionError, message: "db down"
                   end,
                   now_ms: t_cold,
                   backoff_ms: backoff_ms
                 ) == :missing
        end)

        assert :counters.get(evict_calls, 1) == 1

        {:ok, _flag} = FeatureFlags.set_enabled(flag, true)

        assert FeatureFlags.fetch_flag("res_cold_evict",
                 loader: fn ->
                   :counters.add(evict_calls, 1, 1)
                   recovered
                 end,
                 now_ms: t_within_backoff,
                 backoff_ms: backoff_ms
               ) == recovered

        assert :counters.get(evict_calls, 1) == 2
      end)
    end
  end

  describe "warm_cache/0 and flush_cache/0" do
    test "warm_cache/0 populates local cache with 0 PubSub broadcasts and 0 DB queries on subsequent checks",
         %{cache: cache, primary: primary} do
      account = account_fixture()
      {:ok, flag} = FeatureFlags.create_flag(%{name: "warm_flag", enabled: false})
      {:ok, _} = FeatureFlags.set_account_override(flag, account, true)
      {:ok, _} = FeatureFlags.create_flag(%{name: "warm_global", enabled: true})

      :ok = Cache.__primary__().subscribe!(primary, partition: 0)
      parent = self()

      Task.async(fn ->
        Sandbox.allow(GoodBase.Repo, parent, self())

        Cache.with_dynamic_cache(cache, fn ->
          assert {:ok, 2} = FeatureFlags.warm_cache()
        end)
      end)
      |> Task.await()

      refute_receive %CacheEntryEvent{target: {:key, {:feature_flag, :v1, "warm_flag"}}}, 50
      refute_receive %CacheEntryEvent{target: {:key, {:feature_flag, :v1, "warm_global"}}}, 50

      Cache.with_dynamic_cache(cache, fn ->
        {result, queries} =
          count_repo_queries(fn ->
            assert FeatureFlags.enabled?(:warm_flag, account)
            assert FeatureFlags.enabled?(:warm_global)
            :ok
          end)

        assert result == :ok
        assert queries == 0
      end)
    end

    test "flush_cache/0 evicts only feature flag keys and preserves unrelated cache entries", %{
      cache: cache
    } do
      {:ok, _flag} = FeatureFlags.create_flag(%{name: "flush_me", enabled: true})

      Cache.with_dynamic_cache(cache, fn ->
        assert {:ok, 1} = FeatureFlags.warm_cache()
        :ok = Cache.put_local!({:unrelated_key, "keep"}, "still_here", ttl: 60_000)

        assert {true, 0} = count_repo_queries(fn -> FeatureFlags.enabled?(:flush_me) end)

        assert :ok = FeatureFlags.flush_cache()

        {enabled?, queries} = count_repo_queries(fn -> FeatureFlags.enabled?(:flush_me) end)
        assert enabled?
        assert queries > 0
        assert Cache.get!({:unrelated_key, "keep"}) == "still_here"
      end)
    end
  end
end
