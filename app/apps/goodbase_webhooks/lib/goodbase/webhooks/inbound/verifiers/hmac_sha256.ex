defmodule GoodBase.Webhooks.Inbound.Verifiers.HmacSha256 do
  @moduledoc """
  Generic HMAC-SHA256 header verifier.

  Configured via `auth_config`:

    * `"header"` (required) - lowercase header carrying the digest.
    * `"prefix"` (optional, default `""`) - literal prefix stripped before
      comparing (e.g. `"sha256="`).
    * `"encoding"` (optional, default `"hex"`) - `"hex"` (compared
      case-insensitively) or `"base64"`.
    * `"timestamp_header"` (optional) - header carrying Unix seconds; when
      set, freshness is checked against `"timestamp_tolerance_seconds"`
      (default 300s) and the signed payload is `"<timestamp>.<raw_body>"`.
  """

  @default_tolerance_seconds 300

  @doc "Verifies a generic HMAC-SHA256 webhook request."
  @spec verify(Plug.Conn.t(), binary(), [String.t()], map(), DateTime.t()) ::
          {:ok, map()} | {:error, atom()}
  def verify(conn, raw_body, secrets, config, now) do
    header = Map.fetch!(config, "header")
    prefix = Map.get(config, "prefix", "")
    encoding = Map.get(config, "encoding", "hex")
    ts_header = Map.get(config, "timestamp_header")
    tolerance = Map.get(config, "timestamp_tolerance_seconds", @default_tolerance_seconds)

    with {:ok, raw_sig} <- fetch_header(conn, header),
         {:ok, provided} <- strip_prefix(raw_sig, prefix),
         {:ok, signed_payload} <- build_signed_payload(conn, raw_body, ts_header, tolerance, now),
         true <- Enum.any?(secrets, &matches_secret?(provided, &1, signed_payload, encoding)) do
      {:ok, %{}}
    else
      false -> {:error, :invalid_signature}
      {:error, reason} -> {:error, reason}
    end
  end

  defp fetch_header(conn, name) do
    case Plug.Conn.get_req_header(conn, name) do
      [value | _] when value != "" -> {:ok, value}
      _ -> {:error, :missing_headers}
    end
  end

  defp strip_prefix(value, ""), do: {:ok, String.trim(value)}

  defp strip_prefix(value, prefix) do
    trimmed = String.trim(value)

    if String.starts_with?(trimmed, prefix) do
      {:ok, binary_part(trimmed, byte_size(prefix), byte_size(trimmed) - byte_size(prefix))}
    else
      {:error, :invalid_signature}
    end
  end

  defp build_signed_payload(_conn, raw_body, nil, _tolerance, _now), do: {:ok, raw_body}

  defp build_signed_payload(conn, raw_body, ts_header, tolerance, now) do
    with {:ok, ts_str} <- fetch_header(conn, ts_header),
         {ts, ""} <- Integer.parse(String.trim(ts_str)),
         true <- abs(DateTime.to_unix(now) - ts) <= tolerance do
      {:ok, "#{ts}.#{raw_body}"}
    else
      {:error, reason} -> {:error, reason}
      false -> {:error, :timestamp_expired}
      _ -> {:error, :invalid_timestamp}
    end
  end

  defp matches_secret?(provided, secret, payload, "hex") do
    expected = :hmac |> :crypto.mac(:sha256, secret, payload) |> Base.encode16(case: :lower)
    Plug.Crypto.secure_compare(String.downcase(provided), expected)
  end

  defp matches_secret?(provided, secret, payload, "base64") do
    expected = :hmac |> :crypto.mac(:sha256, secret, payload) |> Base.encode64()
    Plug.Crypto.secure_compare(provided, expected)
  end
end
