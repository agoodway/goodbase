defmodule GoodBase.Notifications.Schedule do
  @moduledoc """
  Digest schedule arithmetic: the default schedule and the next send time.

  A digest is due on the days its `cadence` names (`:daily`; `:weekdays`,
  Monday to Friday; `:weekly`, on ISO `weekday`) at the local `send_time` in
  `time_zone`. The next send time is found in the local zone and returned in
  UTC, so 07:00 stays 07:00 across daylight saving changes. A local time in
  a spring-forward gap moves to the first instant after it, and an ambiguous
  one takes the earlier instant (`GoodBase.TimeZone.local_instant/3`).
  """

  alias GoodBase.TimeZone

  @default %{cadence: :weekdays, weekday: 1, send_time: ~T[07:00:00], time_zone: "Etc/UTC"}

  @type fields :: %{
          required(:cadence) => :daily | :weekdays | :weekly,
          required(:weekday) => 1..7,
          required(:send_time) => Time.t(),
          required(:time_zone) => String.t(),
          optional(atom()) => term()
        }

  @doc "The default schedule: weekdays at 07:00 in `Etc/UTC`, weekday 1."
  @spec default() :: fields()
  def default, do: @default

  @doc "The first send time of `schedule` strictly after `now`, in UTC."
  @spec next_after(fields(), DateTime.t()) :: DateTime.t()
  def next_after(schedule, %DateTime{} = now) do
    local_today = now |> DateTime.shift_zone!(schedule.time_zone) |> DateTime.to_date()

    # Eight days ahead covers a weekly slot that already passed today.
    0..8
    |> Stream.map(&Date.add(local_today, &1))
    |> Stream.filter(&due_on?(schedule, &1))
    |> Stream.map(&instant(&1, schedule.send_time, schedule.time_zone))
    |> Enum.find(&(DateTime.compare(&1, now) == :gt))
  end

  defp due_on?(%{cadence: :daily}, _date), do: true
  defp due_on?(%{cadence: :weekdays}, date), do: Date.day_of_week(date) in 1..5
  defp due_on?(%{cadence: :weekly, weekday: weekday}, date), do: Date.day_of_week(date) == weekday

  defp instant(date, time, zone) do
    {:ok, local} = TimeZone.local_instant(date, time, zone)

    local
    |> DateTime.shift_zone!("Etc/UTC")
    |> DateTime.truncate(:second)
    |> Map.put(:microsecond, {0, 6})
  end
end
