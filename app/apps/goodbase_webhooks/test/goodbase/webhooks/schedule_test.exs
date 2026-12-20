defmodule GoodBase.Webhooks.ScheduleTest do
  use ExUnit.Case, async: true

  alias GoodBase.Webhooks.Schedule

  @now ~U[2026-12-10 12:00:00Z]

  defp delay(attempt, retry_after \\ nil) do
    {:retry, seconds} = Schedule.next_delay(attempt, retry_after, @now)
    seconds
  end

  defp assert_about(actual, expected) do
    spread = max(div(expected, 10), 1)

    assert actual in (expected - spread)..(expected + spread),
           "#{actual} is not within 10% of #{expected}"
  end

  test "follows the schedule with jitter, then gives up after the eighth attempt" do
    for {attempt, expected} <- Enum.zip(1..7, [5, 300, 1800, 7200, 18_000, 36_000, 36_000]),
        _ <- 1..20 do
      assert_about(delay(attempt), expected)
    end

    assert Schedule.next_delay(8, nil, @now) == :give_up
    assert Schedule.next_delay(9, "60", @now) == :give_up
    assert Schedule.max_attempts() == 8
  end

  test "Retry-After replaces the step only when it asks for longer" do
    assert_about(delay(2, "120"), 300)
    assert delay(2, "3600") == 3600
    assert delay(1, " 60 ") == 60
  end

  test "Retry-After as an HTTP date" do
    assert delay(2, "Thu, 10 Dec 2026 14:00:00 GMT") == 7200
    # In the past: the schedule's step.
    assert_about(delay(2, "Thu, 10 Dec 2026 11:00:00 GMT"), 300)
  end

  test "Retry-After is capped at ten hours and garbage is ignored" do
    assert delay(2, "999999") == 36_000
    assert_about(delay(2, "soon"), 300)
    assert_about(delay(2, "-5"), 300)
    assert_about(delay(2, "Thu, 99 Dec 2026 14:00:00 GMT"), 300)
  end
end
