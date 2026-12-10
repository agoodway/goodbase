defmodule GoodBase.Issues.HeartbeatMonitor.Sanitize do
  @moduledoc """
  Bounds arbitrary terms to JSON-safe strings for heartbeat ping payloads and
  failure logs.
  """

  @max_length 200

  @doc "Converts `value` into a string capped at #{@max_length} characters."
  @spec sanitize(term()) :: String.t()
  def sanitize(value) when is_binary(value), do: String.slice(value, 0, @max_length)

  def sanitize(value) when is_atom(value),
    do: value |> Atom.to_string() |> String.slice(0, @max_length)

  def sanitize(value) when is_number(value), do: to_string(value)

  def sanitize(value),
    do: value |> inspect(limit: 5, printable_limit: @max_length) |> String.slice(0, @max_length)
end
