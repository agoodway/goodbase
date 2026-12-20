defmodule GoodBase.Support.RateLimitTest do
  use GoodBase.Support.DataCase, async: false

  alias GoodBase.Support.{RateLimit, VisitorToken}
  alias GoodBase.TestEnv

  setup do
    TestEnv.put_env_on_exit(:goodbase, GoodBase.RateLimit, enabled: true, buckets: [])
    GoodBase.RateLimit.reset()
    on_exit(&GoodBase.RateLimit.reset/0)

    TestEnv.put_env_on_exit(:goodbase_support, :rate_limits,
      anonymous_session: [window_seconds: 3_600, ip_limit: 2],
      anonymous_message: [window_seconds: 600, ip_limit: 5, visitor_limit: 2],
      anonymous_attachment: [window_seconds: 3_600, ip_limit: 3, visitor_limit: 2]
    )

    :ok
  end

  test "enforces per-IP limits for anonymous sessions and emits telemetry on rejection" do
    ref = make_ref()
    parent = self()

    :telemetry.attach(
      ref,
      [:goodbase_support, :rate_limit, :rejected],
      fn event, measurements, metadata, _ ->
        send(parent, {ref, event, measurements, metadata})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(ref) end)

    ip = "203.0.113.#{System.unique_integer([:positive]) |> rem(250)}"
    assert :ok == RateLimit.check(:anonymous_session, ip)
    assert :ok == RateLimit.check(:anonymous_session, ip)
    assert {:error, :rate_limited} == RateLimit.check(:anonymous_session, ip)

    assert_receive {^ref, [:goodbase_support, :rate_limit, :rejected], %{count: 1},
                    %{kind: :anonymous_session}}
  end

  test "enforces per-visitor limits independently of per-IP limits" do
    ip = "198.51.100.42"
    v1 = VisitorToken.hash("visitor-one")
    v2 = VisitorToken.hash("visitor-two")

    assert :ok == RateLimit.check(:anonymous_message, ip, v1)
    assert :ok == RateLimit.check(:anonymous_message, ip, v1)
    assert {:error, :rate_limited} == RateLimit.check(:anonymous_message, ip, v1)

    # A different visitor on the same IP still has quota under ip_limit: 5
    assert :ok == RateLimit.check(:anonymous_message, ip, v2)
  end

  test "enforces anonymous attachment limits per visitor and IP" do
    ip = "198.51.100.99"
    v1 = VisitorToken.hash("attach-visitor-one")
    v2 = VisitorToken.hash("attach-visitor-two")

    assert :ok == RateLimit.check(:anonymous_attachment, ip, v1)
    assert :ok == RateLimit.check(:anonymous_attachment, ip, v1)
    assert {:error, :rate_limited} == RateLimit.check(:anonymous_attachment, ip, v1)

    # Second visitor uses remaining IP slot (ip_limit: 3), then IP blocks further uploads
    assert :ok == RateLimit.check(:anonymous_attachment, ip, v2)
    assert {:error, :rate_limited} == RateLimit.check(:anonymous_attachment, ip, v2)
  end

  test "a check with a short window leaves longer windows alone" do
    TestEnv.put_env_on_exit(:goodbase_support, :rate_limits,
      anonymous_session: [window_seconds: 86_400, ip_limit: 1],
      anonymous_message: [window_seconds: 1, ip_limit: 5, visitor_limit: 5]
    )

    ip = "198.51.100.7"
    assert :ok == RateLimit.check(:anonymous_session, ip)
    assert :ok == RateLimit.check(:anonymous_message, ip, VisitorToken.hash("visitor"))
    assert {:error, :rate_limited} == RateLimit.check(:anonymous_session, ip)
  end

  test "a limit of 0 turns that limit off" do
    TestEnv.put_env_on_exit(:goodbase_support, :rate_limits, anonymous_session: [ip_limit: 0])

    for _ <- 1..20, do: assert(:ok == RateLimit.check(:anonymous_session, "198.51.100.8"))
  end

  test "the installation's rate limit toggle turns the limits off" do
    TestEnv.put_env_on_exit(:goodbase, GoodBase.RateLimit, enabled: false, buckets: [])

    for _ <- 1..3, do: assert(:ok == RateLimit.check(:anonymous_session, "198.51.100.9"))
  end
end
