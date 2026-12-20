defmodule GoodBase.Webhooks.Inbound.Verifiers.StandardWebhooks do
  @moduledoc """
  Standard Webhooks (https://www.standardwebhooks.com) verifier.

  Requires `webhook-id`, `webhook-timestamp`, and `webhook-signature` headers,
  checks timestamp freshness within `timestamp_tolerance_seconds` (default
  300s), and verifies `v1,<base64 HMAC-SHA256>` across active `whsec_` secrets
  via `GoodBase.Webhooks.Signature.verify/5`.
  """

  alias GoodBase.Webhooks.Signature

  @default_tolerance_seconds 300

  @doc "Verifies a Standard Webhooks request."
  @spec verify(Plug.Conn.t(), binary(), [String.t()], map(), DateTime.t()) ::
          {:ok, %{external_id: String.t()}} | {:error, atom()}
  def verify(conn, raw_body, secrets, config, now) do
    tolerance = Map.get(config, "timestamp_tolerance_seconds", @default_tolerance_seconds)

    with {:ok, id} <- fetch_header(conn, "webhook-id"),
         {:ok, ts_str} <- fetch_header(conn, "webhook-timestamp"),
         {:ok, sig} <- fetch_header(conn, "webhook-signature"),
         {:ok, timestamp} <- parse_timestamp(ts_str),
         :ok <- check_tolerance(timestamp, now, tolerance),
         true <-
           Enum.any?(secrets, &Signature.verify(sig, &1, id, timestamp, raw_body)) do
      {:ok, %{external_id: id}}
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

  defp parse_timestamp(value) do
    case Integer.parse(String.trim(value)) do
      {ts, ""} -> {:ok, ts}
      _ -> {:error, :invalid_timestamp}
    end
  end

  defp check_tolerance(timestamp, now, tolerance) do
    diff = abs(DateTime.to_unix(now) - timestamp)
    if diff <= tolerance, do: :ok, else: {:error, :timestamp_expired}
  end
end
