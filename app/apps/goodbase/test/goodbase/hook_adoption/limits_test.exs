defmodule GoodBase.HookAdoption.LimitsTest do
  use GoodBase.DataCase, async: false

  alias GoodBase.{Hooks, RateLimit, TestEnv}
  alias GoodBase.Hooks.Handler

  def hit(key, scale, limit, cost) do
    send(self(), {:hit, key, scale, limit, cost})
    {:deny, 2_001}
  end

  def resolve(bucket, id, context) do
    send(self(), {:legacy, bucket, id, context})
    Process.get(:resolution, :default)
  end

  setup do
    TestEnv.put_env_on_exit(:goodbase, Hooks, Application.get_env(:goodbase, Hooks, []))

    unless RateLimit in Hooks.sources(),
      do: TestEnv.merge_keyword_env(:goodbase, Hooks, sources: [RateLimit])

    TestEnv.put_env_on_exit(:goodbase, RateLimit,
      enabled: true,
      backend: __MODULE__,
      buckets: [off: false, zero: [limit: 0], sample: [scale: 1234, limit: 9]],
      limit_resolver: {__MODULE__, :resolve}
    )
  end

  test "disabled and unknown buckets short circuit before resolution" do
    install([])
    assert {:allow, 0} = RateLimit.check(:off, "id")
    assert {:allow, 0} = RateLimit.check(:zero, "id")

    assert_raise ArgumentError, ~r/unknown rate limit bucket/, fn ->
      RateLimit.check(:missing, "id")
    end

    refute_received {:legacy, _, _, _}
  end

  test "one private resolver call preserves weighted denial, retry and safe telemetry" do
    install([])
    Process.put(:resolution, {:ok, {5, 321}})
    event = [:goodbase, :rate_limit, :denied]
    ref = :telemetry_test.attach_event_handlers(self(), [event])

    assert {:deny, ms} =
             RateLimit.check_all([sample: "private", sample: "skip"],
               context: :custom,
               account_id: "A",
               increment: 2
             )

    assert ms == 2_001
    assert RateLimit.retry_after_seconds(ms) == 3
    assert_received {:legacy, :sample, "private", :custom}
    assert_received {:hit, "sample:private", 321, 5, 2}
    assert_received {^event, ^ref, %{retry_after_ms: ^ms}, meta}
    assert meta == %{bucket: :sample, account_id: "A"}
    refute_received {:legacy, _, _, _}
    refute_received {:hit, _, _, _, _}
  end

  test "unmatched returns retain configured and inline defaults with options as context" do
    install([])

    for result <- [:default, {:error, :unknown}, {:ok, {0, 100}}, {:ok, {5, -1}}, {:ok, {1.5, 4}}] do
      Process.put(:resolution, result)
      assert {:deny, _} = RateLimit.check(:sample, "id", increment: 2)
      assert_received {:legacy, :sample, "id", %{increment: 2}}
      assert_received {:hit, _, 1234, 9, 2}
      assert {:deny, _} = RateLimit.check(:inline, "id", scale: 77, limit: 2, increment: 3)
      assert_received {:hit, _, 77, 2, 3}
    end
  end

  def handlers do
    [
      %Handler{
        key: "rate_limit.bucket",
        kind: :resolve,
        version: 1,
        mode: :override,
        id: "test.limit",
        callback: __MODULE__
      }
    ]
  end

  def call(_, %{"bucket" => "inline"} = data), do: {:ok, Map.delete(data, "bucket")}

  def call(inv, data) do
    send(self(), {:override, inv.context, data})
    Process.get(:native, {:ok, %{"limit" => 7, "window_ms" => 345}})
  end

  test "an override can retain each caller's inline defaults" do
    TestEnv.merge_keyword_env(:goodbase, RateLimit, limit_resolver: nil)
    install([__MODULE__])

    for {window, limit} <- [{777, 3}, {3000, 12}] do
      assert {:deny, _} =
               RateLimit.check(:inline, "id", scale: window, limit: limit, increment: 2)

      assert_received {:hit, "inline:id", ^window, ^limit, 2}
    end
  end

  defp candidate(providers) do
    TestEnv.merge_keyword_env(:goodbase, Hooks, providers: providers)
    rt = Hooks.build_runtime!()
    :ok = RateLimit.validate_overlap!(rt)
    rt
  end

  defp install(providers) do
    previous = Hooks.runtime()
    on_exit(fn -> :persistent_term.put(Hooks, previous) end)
    :persistent_term.put(Hooks, candidate(providers))
  end

  test "boot rejects a second override and dispatch rechecks changed config" do
    assert_raise ArgumentError, ~r/test.limit conflicts with limit_resolver/, fn ->
      candidate([__MODULE__])
    end

    TestEnv.merge_keyword_env(:goodbase, RateLimit, limit_resolver: nil)
    install([__MODULE__])
    TestEnv.merge_keyword_env(:goodbase, RateLimit, limit_resolver: {__MODULE__, :resolve})

    assert_raise ArgumentError, ~r/conflicts with limit_resolver/, fn ->
      RateLimit.check(:sample, "id", increment: 2)
    end

    refute_received {:legacy, _, _, _}
    refute_received {:override, _, _}
    refute_received {:hit, _, _, _, _}
  end

  test "native override sees only the bucket and defaults and cannot supply a nonpositive limit" do
    TestEnv.merge_keyword_env(:goodbase, RateLimit, limit_resolver: nil)
    install([__MODULE__])

    assert {:deny, 2_001} =
             RateLimit.check(:sample, "secret", account_id: "A", context: :private, increment: 2)

    assert_received {:override, ctx, data}
    assert ctx == Hooks.Context.installation!(nil)
    assert data == %{"bucket" => "sample", "limit" => 9, "window_ms" => 1234}
    assert_received {:hit, "sample:secret", 345, 7, 2}
    refute_received {:override, _, _}
    Process.put(:native, {:ok, %{"limit" => 0, "window_ms" => 100}})

    assert_raise ArgumentError, ~r/invalid rate limit resolution/, fn ->
      RateLimit.check(:sample, "secret", increment: 2)
    end

    refute_received {:hit, _, _, _, _}
  end

  test "resolve invokes the configured default when there is no override" do
    TestEnv.merge_keyword_env(:goodbase, RateLimit, limit_resolver: nil)
    install([])
    event = [:goodbase, :hooks, :dispatch, :stop]
    ref = :telemetry_test.attach_event_handlers(self(), [event])
    assert {:deny, _} = RateLimit.check(:sample, "secret", increment: 2)
    assert_received {:hit, _, 1234, 9, 2}
    assert_received {^event, ^ref, _, meta}

    assert meta == %{
             key: "rate_limit.bucket",
             kind: :resolve,
             account_id: nil,
             correlation_id: nil,
             outcome: :ok
           }
  end
end
