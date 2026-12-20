defmodule GoodBase.Runtime.Production.Fields do
  @moduledoc "Scalar checks for internal production bindings. No coercion or atom creation."

  @doc "Checks canonical account, membership and key identifiers."
  @spec uuid?(term()) :: boolean()
  def uuid?(id) do
    is_binary(id) and byte_size(id) == 36 and
      Regex.match?(~r/\A[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}\z/, id)
  end

  @doc "Checks a bounded operator alias."
  @spec label?(term()) :: boolean()
  def label?(value) do
    is_binary(value) and byte_size(value) in 1..96 and
      Regex.match?(~r/\A[a-zA-Z0-9][a-zA-Z0-9_.-]*\z/, value)
  end

  @doc "Checks an opaque server ID against its expected namespace."
  @spec id?(term(), binary()) :: boolean()
  def id?(value, prefix) when is_binary(value) and byte_size(value) == byte_size(prefix) + 32 do
    case value do
      <<^prefix::binary, hex::binary>> -> Regex.match?(~r/\A[0-9a-f]{32}\z/, hex)
      _ -> false
    end
  end

  def id?(_, _), do: false

  @doc "Only ISO UTC instants may participate in expiry decisions."
  @spec utc?(term()) :: boolean()
  def utc?(%DateTime{
        calendar: Calendar.ISO,
        time_zone: "Etc/UTC",
        utc_offset: 0,
        std_offset: 0,
        year: y,
        month: m,
        day: d,
        hour: h,
        minute: min,
        second: s,
        microsecond: {us, precision}
      })
      when y in 1..9999 and m in 1..12 and d in 1..31 and h in 0..23 and
             min in 0..59 and s in 0..59 and us in 0..999_999 and precision in 0..6,
      do: Calendar.ISO.valid_date?(y, m, d)

  def utc?(_), do: false
end
