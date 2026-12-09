defmodule GoodBase.TimeZone do
  @moduledoc """
  IANA time zone names, checked against the configured time zone database
  (`config :elixir, :time_zone_database`, `Tz.TimeZoneDatabase`).
  """

  @doc """
  True for a name of 1 to 255 characters that the database knows. Links
  (`US/Eastern`) and fixed zones (`Etc/GMT+5`, `UTC`) count.
  """
  @spec valid?(term()) :: boolean()
  def valid?(name) when is_binary(name) and byte_size(name) in 1..255,
    do: match?({:ok, _}, DateTime.now(name))

  def valid?(_name), do: false

  @doc """
  The instant of local `date` and `time` in `zone`. A time in a
  spring-forward gap moves to the first instant after the gap; an ambiguous
  time in a fall-back overlap takes the earlier instant.
  """
  @spec local_instant(Date.t(), Time.t(), String.t()) :: {:ok, DateTime.t()} | {:error, term()}
  def local_instant(%Date{} = date, %Time{} = time, zone) do
    case DateTime.new(date, time, zone) do
      {:ok, instant} -> {:ok, instant}
      {:ambiguous, first, _later} -> {:ok, first}
      {:gap, _before, after_gap} -> {:ok, after_gap}
      {:error, reason} -> {:error, reason}
    end
  end
end
