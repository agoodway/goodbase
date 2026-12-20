defmodule GoodBaseWeb.Format do
  @moduledoc """
  Text formats shared by the pages, so one value reads the same everywhere.
  """

  @doc """
  Formats a time as `2026-12-19 13:05 UTC`.

  A `NaiveDateTime` is read as UTC. `nil` gives the `:empty` text, `"—"` by
  default.
  """
  @spec timestamp(DateTime.t() | NaiveDateTime.t() | nil, keyword()) :: String.t()
  def timestamp(value, opts \\ [])
  def timestamp(nil, opts), do: Keyword.get(opts, :empty, "—")

  def timestamp(%type{} = value, _opts) when type in [DateTime, NaiveDateTime],
    do: Calendar.strftime(value, "%Y-%m-%d %H:%M UTC")

  @doc """
  Formats a byte count as `B`, `KB`, `MB` or `GB`.

  KB and MB take one decimal place, GB two. `:base` is `1_024` (default) or
  `1_000`. Anything but a non-negative integer gives the `:empty` text, `"—"`
  by default.
  """
  @spec bytes(term(), keyword()) :: String.t()
  def bytes(value, opts \\ [])

  def bytes(value, opts) when is_integer(value) and value >= 0 do
    base = Keyword.get(opts, :base, 1_024)

    cond do
      value >= base * base * base -> "#{Float.round(value / (base * base * base), 2)} GB"
      value >= base * base -> "#{Float.round(value / (base * base), 1)} MB"
      value >= base -> "#{Float.round(value / base, 1)} KB"
      true -> "#{value} B"
    end
  end

  def bytes(_value, opts), do: Keyword.get(opts, :empty, "—")
end
