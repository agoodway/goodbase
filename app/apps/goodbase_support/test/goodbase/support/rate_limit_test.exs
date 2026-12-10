defmodule GoodBase.Support.RateLimitTest do
  use GoodBase.Support.DataCase, async: false

  alias GoodBase.Support.{RateLimit, VisitorToken}

  setup do
    previous = Application.fetch_env(:goodbase_support, :rate_limits)

    on_exit(fn ->
      case previous do
        {:ok, val} -> Application.put_env(:goodbase_support, :rate_limits, val)
        :error -> Application.delete_env(:goodbase_support, :rate_limits)
      end
    end)

    Application.put_env(:goodbase_support, :rate_limits,
      anonymous_session: [window_seconds: 3_600, ip_limit: 2],
      anonymous_message: [window_seconds: 600, ip_limit: 5, visitor_limit: 2]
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
end
