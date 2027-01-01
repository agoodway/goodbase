defmodule GoodBase.Runtime.Production.Fields do
  @moduledoc "Scalar checks for internal production bindings. No coercion or atom creation."

  defguardp alphanumeric(c) when c in ?a..?z or c in ?A..?Z or c in ?0..?9
  @hex List.to_tuple(for c <- 0..255, do: c in ?0..?9 or c in ?a..?f)
  defguardp hex(c) when elem(@hex, c)
  defguardp hex4(a, b, c, d) when hex(a) and hex(b) and hex(c) and hex(d)

  @doc "Checks canonical account, membership and key identifiers."
  @spec uuid?(term()) :: boolean()
  def uuid?(
        <<a1, a2, a3, a4, a5, a6, a7, a8, ?-, b1, b2, b3, b4, ?-, c1, c2, c3, c4, ?-, d1, d2, d3,
          d4, ?-, e1, e2, e3, e4, e5, e6, e7, e8, e9, e10, e11, e12>>
      )
      when hex4(a1, a2, a3, a4) and hex4(a5, a6, a7, a8) and hex4(b1, b2, b3, b4) and
             hex4(c1, c2, c3, c4) and hex4(d1, d2, d3, d4) and hex4(e1, e2, e3, e4) and
             hex4(e5, e6, e7, e8) and hex4(e9, e10, e11, e12),
      do: true

  def uuid?(_), do: false

  @doc "Checks a bounded operator alias."
  @spec label?(term()) :: boolean()
  def label?(<<first, rest::binary>>) when alphanumeric(first) and byte_size(rest) < 96,
    do: label_rest?(rest)

  def label?(_), do: false

  defp label_rest?(<<c, rest::binary>>) when alphanumeric(c) or c in [?_, ?., ?-],
    do: label_rest?(rest)

  defp label_rest?(rest), do: rest == <<>>

  @doc "Checks an opaque server ID against its expected namespace."
  @spec id?(term(), binary()) :: boolean()
  def id?(value, prefix) when is_binary(value) and byte_size(value) == byte_size(prefix) + 32 do
    case value do
      <<^prefix::binary, hex::binary>> -> hex?(hex)
      _ -> false
    end
  end

  def id?(_, _), do: false

  # id?/2 passes exactly 32 bytes, so four at a time leaves no remainder.
  defp hex?(<<a, b, c, d, rest::binary>>) when hex4(a, b, c, d), do: hex?(rest)
  defp hex?(rest), do: rest == <<>>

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
