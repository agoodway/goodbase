defmodule GoodBase.Spending.Window do
  @moduledoc false

  @windows ~w(daily weekly monthly)

  @doc "Lists the supported control windows from shortest to longest."
  def all, do: @windows

  @doc "Accepts only a supported window name."
  def valid?(window), do: window in @windows

  @doc "A new window starts a fresh generation, even if this period was used before."
  def bucket(control, day) do
    key = bucket(control.window, day, control.target)

    if control.window_generation == 0,
      do: key,
      else: key <> "/generation/#{control.window_generation}"
  end

  @doc "Names the exposure bucket for a target in the UTC period containing `day`."
  def bucket("daily", day, target), do: Date.to_iso8601(day) <> "/" <> target

  def bucket("weekly", day, target),
    do: "week/" <> Date.to_iso8601(Date.beginning_of_week(day)) <> "/" <> target

  def bucket("monthly", day, target),
    do: "month/" <> Date.to_iso8601(Date.beginning_of_month(day)) <> "/" <> target

  @doc "Returns the window of a period bucket and the UTC instant its period ends."
  def reset("week/" <> <<start::binary-size(10), "/", _::binary>>),
    do: {"weekly", midnight(Date.add(Date.from_iso8601!(start), 7))}

  def reset("month/" <> <<start::binary-size(10), "/", _::binary>>),
    do: {"monthly", midnight(Date.shift(Date.from_iso8601!(start), month: 1))}

  def reset(<<day::binary-size(10), "/", _::binary>>),
    do: {"daily", midnight(Date.add(Date.from_iso8601!(day), 1))}

  defp midnight(day), do: DateTime.new!(day, ~T[00:00:00], "Etc/UTC")
end
