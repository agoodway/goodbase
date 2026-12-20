defmodule GoodBase.Notifications.ScheduleTest do
  use ExUnit.Case, async: true

  alias GoodBase.Notifications.Schedule
  alias GoodBase.TimeZone

  defp daily(time, zone),
    do: %{cadence: :daily, weekday: 1, send_time: time, time_zone: zone}

  describe "next_after/2" do
    test "keeps local wall-clock time across both daylight saving changes" do
      schedule = daily(~T[07:00:00], "America/New_York")

      assert Schedule.next_after(schedule, ~U[2026-03-07 13:00:00Z]) ==
               ~U[2026-03-08 11:00:00.000000Z]

      assert Schedule.next_after(schedule, ~U[2026-10-31 12:00:00Z]) ==
               ~U[2026-11-01 12:00:00.000000Z]
    end

    test "a local time in the spring-forward gap moves to the first instant after it" do
      schedule = daily(~T[02:30:00], "America/New_York")

      # 02:30 does not exist on 2026-03-08; 03:00 EDT is 07:00Z.
      assert Schedule.next_after(schedule, ~U[2026-03-08 05:00:00Z]) ==
               ~U[2026-03-08 07:00:00.000000Z]
    end

    test "an ambiguous local time takes the earlier instant" do
      schedule = daily(~T[01:30:00], "America/New_York")

      # 01:30 happens twice on 2026-11-01: 05:30Z (EDT) then 06:30Z (EST).
      assert Schedule.next_after(schedule, ~U[2026-11-01 04:00:00Z]) ==
               ~U[2026-11-01 05:30:00.000000Z]
    end

    test "the default schedule skips the weekend" do
      # Friday 08:00Z is after Friday's 07:00 slot.
      assert Schedule.next_after(Schedule.default(), ~U[2026-10-16 08:00:00Z]) ==
               ~U[2026-10-19 07:00:00.000000Z]
    end

    test "weekly goes to the next week once this week's slot has passed" do
      schedule = %{
        cadence: :weekly,
        weekday: 5,
        send_time: ~T[16:00:00],
        time_zone: "America/Chicago"
      }

      # Friday 2026-10-16 16:00 CDT is 21:00Z; 22:00Z is after it.
      assert Schedule.next_after(schedule, ~U[2026-10-16 22:00:00Z]) ==
               ~U[2026-10-23 21:00:00.000000Z]

      assert Schedule.next_after(schedule, ~U[2026-10-16 20:00:00Z]) ==
               ~U[2026-10-16 21:00:00.000000Z]
    end

    test "a now exactly on a slot gives the next slot" do
      schedule = daily(~T[07:00:00], "Etc/UTC")

      assert Schedule.next_after(schedule, ~U[2026-10-16 07:00:00Z]) ==
               ~U[2026-10-17 07:00:00.000000Z]
    end
  end

  describe "TimeZone.valid?/1" do
    test "accepts IANA names, links and fixed zones" do
      for zone <- ["America/New_York", "US/Eastern", "Etc/UTC", "Etc/GMT+5"] do
        assert TimeZone.valid?(zone), zone
      end
    end

    test "rejects unknown, empty, over-long and non-string names" do
      for zone <- ["Mars/Olympus", "", String.duplicate("a", 256), nil, 5] do
        refute TimeZone.valid?(zone)
      end
    end
  end
end
