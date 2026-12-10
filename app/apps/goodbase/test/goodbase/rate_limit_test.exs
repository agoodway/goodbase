defmodule GoodBase.RateLimitTest do
  use GoodBase.DataCase, async: false

  import GoodBase.AccountsFixtures

  alias GoodBase.RateLimit
  alias GoodBase.RateLimit.Listener
  alias GoodBase.Settings
  alias GoodBase.Settings.{Cache, Catalog}

  defmodule FakeBackend do
    def hit(key, scale, limit) do
      send(self(), {:fake_hit, key, scale, limit, 1})
      {:allow, 1}
    end

    def hit(key, scale, limit, increment) do
      send(self(), {:fake_hit, key, scale, limit, increment})
      {:deny, 2_500}
    end
  end

  setup do
    original = Application.get_env(:goodbase, RateLimit)
    Application.put_env(:goodbase, RateLimit, enabled: true, buckets: [])
    RateLimit.reset()

    on_exit(fn ->
      RateLimit.reset()
      System.delete_env("RATE_LIMIT_ENABLED")

      Enum.each(Catalog.grouped(), fn {_source, settings} ->
        Enum.each(settings, &Cache.delete(&1.key))
      end)

      if original,
        do: Application.put_env(:goodbase, RateLimit, original),
        else: Application.delete_env(:goodbase, RateLimit)
    end)

    :ok
  end

  describe "hit/3 and hit/4" do
    test "allows up to limit and denies past it with a positive wait time" do
      key = "test:hit:#{System.unique_integer([:positive])}"

      assert {:allow, 1} = RateLimit.hit(key, 60_000, 2)
      assert {:allow, 2} = RateLimit.hit(key, 60_000, 2)
      assert {:deny, retry_after_ms} = RateLimit.hit(key, 60_000, 2)
      assert is_integer(retry_after_ms) and retry_after_ms > 0
    end

    test "supports weighted increments and isolates distinct keys" do
      key_a = "test:weight:a:#{System.unique_integer([:positive])}"
      key_b = "test:weight:b:#{System.unique_integer([:positive])}"

      assert {:allow, 3} = RateLimit.hit(key_a, 60_000, 5, 3)
      assert {:deny, _ms} = RateLimit.hit(key_a, 60_000, 5, 3)
      assert {:allow, 3} = RateLimit.hit(key_b, 60_000, 5, 3)
    end

    test "bypasses storage when disabled" do
      Application.put_env(:goodbase, RateLimit, enabled: false)
      key = "test:disabled:#{System.unique_integer([:positive])}"

      assert {:allow, 1} = RateLimit.hit(key, 60_000, 1)
      assert {:allow, 1} = RateLimit.hit(key, 60_000, 1)
    end
  end

  describe "PubSub synchronization" do
    test "broadcasts allowed hits and does not broadcast denied hits" do
      :ok = Phoenix.PubSub.subscribe(GoodBase.PubSub, RateLimit.topic())
      key = "test:pubsub:#{System.unique_integer([:positive])}"
      current_node = node()

      assert {:allow, 1} = RateLimit.hit(key, 60_000, 1)
      assert_receive {:inc, ^current_node, ^key, 60_000, 1}

      assert {:deny, _ms} = RateLimit.hit(key, 60_000, 1)
      refute_receive {:inc, _, ^key, _, _}
    end

    test "listener applies remote node increments and ignores local node messages" do
      key = "test:remote:#{System.unique_integer([:positive])}"
      listener = Process.whereis(Listener)
      assert is_pid(listener)

      send(listener, {:inc, node(), key, 60_000, 5})
      _ = :sys.get_state(listener)
      assert {:allow, 1} = RateLimit.hit(key, 60_000, 3)

      send(listener, {:inc, :other@node, key, 60_000, 2})
      _ = :sys.get_state(listener)
      assert {:deny, _ms} = RateLimit.hit(key, 60_000, 3)
    end
  end

  describe "check/3 and check_all/2" do
    @doc false
    def forward_telemetry(event, measurements, metadata, pid) do
      send(pid, {:telemetry, event, measurements, metadata})
    end

    test "uses configured bucket overrides and false disables a bucket" do
      Application.put_env(:goodbase, RateLimit,
        enabled: true,
        buckets: [api: [scale: 60_000, limit: 1], login_email: false]
      )

      assert {:allow, 1} = RateLimit.check(:api, "key-1")
      assert {:deny, _ms} = RateLimit.check(:api, "key-1")

      assert {:allow, 0} = RateLimit.check(:login_email, "user@example.com")
      assert {:allow, 0} = RateLimit.check(:login_email, "user@example.com")
    end

    test "supports inline scale and limit and lets config override them" do
      assert {:allow, 1} = RateLimit.check(:export_csv, "acct-1", scale: 60_000, limit: 1)
      assert {:deny, _ms} = RateLimit.check(:export_csv, "acct-1", scale: 60_000, limit: 1)

      Application.put_env(:goodbase, RateLimit, enabled: true, buckets: [export_csv: false])
      assert {:allow, 0} = RateLimit.check(:export_csv, "acct-1", scale: 60_000, limit: 1)
    end

    test "raises ArgumentError for an unknown bucket without inline limits" do
      assert_raise ArgumentError, ~r/unknown rate limit bucket/, fn ->
        RateLimit.check(:does_not_exist, "id-1")
      end
    end

    test "emits telemetry on denial without leaking the identifier" do
      handler_id = {__MODULE__, make_ref()}

      :ok =
        :telemetry.attach(
          handler_id,
          [:goodbase, :rate_limit, :denied],
          &__MODULE__.forward_telemetry/4,
          self()
        )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      Application.put_env(:goodbase, RateLimit,
        enabled: true,
        buckets: [api: [scale: 60_000, limit: 1]]
      )

      assert {:allow, 1} = RateLimit.check(:api, "secret-id", account_id: "acct-42")
      refute_receive {:telemetry, _, _, _}

      assert {:deny, retry_after_ms} = RateLimit.check(:api, "secret-id", account_id: "acct-42")

      assert_receive {:telemetry, [:goodbase, :rate_limit, :denied],
                      %{count: 1, retry_after_ms: ^retry_after_ms}, metadata}

      assert metadata == %{bucket: :api, account_id: "acct-42"}
    end

    test "check_all/2 skips nil and blank identifiers and stops on the first denial" do
      Application.put_env(:goodbase, RateLimit,
        enabled: true,
        buckets: [
          login_ip: [scale: 60_000, limit: 1],
          login_email: [scale: 60_000, limit: 1]
        ]
      )

      assert :ok = RateLimit.check_all([{:login_ip, nil}, {:login_email, ""}])
      assert :ok = RateLimit.check_all([{:login_ip, "1.2.3.4"}, {:login_email, "a@example.com"}])

      assert {:deny, _ms} =
               RateLimit.check_all([{:login_ip, "1.2.3.4"}, {:login_email, "b@example.com"}])

      # Second bucket was not consumed because the first denied.
      assert {:allow, 1} = RateLimit.check(:login_email, "b@example.com")
    end
  end

  describe "retry_after_seconds/1" do
    test "rounds up and floors at 1 second" do
      assert RateLimit.retry_after_seconds(0) == 1
      assert RateLimit.retry_after_seconds(1) == 1
      assert RateLimit.retry_after_seconds(500) == 1
      assert RateLimit.retry_after_seconds(1_000) == 1
      assert RateLimit.retry_after_seconds(1_001) == 2
      assert RateLimit.retry_after_seconds(61_500) == 62
    end
  end

  describe "GoodBase.Settings integration" do
    test "overrides enabled, limit, and window_seconds at runtime" do
      scope = user_scope_fixture()

      assert :ok = Settings.put("rate_limit:api_limit", "2", scope)
      assert :ok = Settings.put("rate_limit:api_window_seconds", "30", scope)
      assert RateLimit.bucket_config(:api) == [scale: 30_000, limit: 2]

      assert {:allow, 1} = RateLimit.check(:api, "acct-key")
      assert {:allow, 2} = RateLimit.check(:api, "acct-key")
      assert {:deny, retry_after_ms} = RateLimit.check(:api, "acct-key")
      assert retry_after_ms <= 30_000

      assert :ok = Settings.put("rate_limit:api_limit", "0", scope)
      assert RateLimit.bucket_config(:api) == false
      assert {:allow, 0} = RateLimit.check(:api, "acct-key")

      assert :ok = Settings.reset("rate_limit:api_limit", scope)
      assert :ok = Settings.put("rate_limit:enabled", "false", scope)
      refute RateLimit.enabled?()
      assert {:allow, 1} = RateLimit.check(:api, "acct-key")
    end

    test "RATE_LIMIT_ENABLED locks rate_limit:enabled" do
      scope = user_scope_fixture()
      System.put_env("RATE_LIMIT_ENABLED", "true")

      assert Settings.locked?(Catalog.fetch!("rate_limit:enabled"))
      assert {:error, :locked} = Settings.put("rate_limit:enabled", "false", scope)
      assert RateLimit.enabled?()
    end

    test "config buckets with window_seconds show up as configured defaults" do
      Application.put_env(:goodbase, RateLimit,
        enabled: true,
        buckets: [api: [window_seconds: 45, limit: 75]]
      )

      assert Settings.get("rate_limit:api_limit") == 75
      assert Settings.get("rate_limit:api_window_seconds") == 45
      assert RateLimit.bucket_config(:api) == [scale: 45_000, limit: 75]
    end
  end

  describe "custom backend" do
    test "delegates hits without PubSub broadcast and returns empty children" do
      :ok = Phoenix.PubSub.subscribe(GoodBase.PubSub, RateLimit.topic())
      Application.put_env(:goodbase, RateLimit, enabled: true, backend: FakeBackend)

      assert RateLimit.children() == []
      assert {:allow, 1} = RateLimit.hit("k1", 10_000, 5)
      assert_received {:fake_hit, "k1", 10_000, 5, 1}
      refute_receive {:inc, _, "k1", _, _}

      assert {:deny, 2_500} = RateLimit.hit("k2", 10_000, 5, 2)
      assert_received {:fake_hit, "k2", 10_000, 5, 2}
    end
  end
end
