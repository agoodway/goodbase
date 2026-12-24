defmodule GoodBase.Payments.Stripe.Signature do
  @moduledoc """
  Verifies Stripe `Stripe-Signature` webhook headers against active signing
  secrets (`[current]` or `[current, previous]` during secret rotation).

  Splits the header on `,` then `=`, keeps `t` and every `v1` signature, and
  ignores `v0` (sandbox fake signatures) plus unsigned debug keys (`secret`,
  `destination`, `payload`) and unknown keys. Rejects timestamps outside the
  tolerance window (default 300 seconds; tolerance `<= 0` is forbidden).
  """

  alias Plug.Conn

  @default_tolerance_seconds 300

  @doc """
  Verifies the `Stripe-Signature` header on `conn` against `raw_body` and
  `secrets`.

  Options:
  - `:tolerance` — positive integer tolerance in seconds (default `300`)
  - `:now` — Unix timestamp in seconds (default `System.system_time(:second)`)
  """
  @spec verify(Conn.t(), binary(), [String.t()], keyword()) ::
          :ok | {:error, :missing_signature | :invalid_signature | :stale_timestamp}
  def verify(%Conn{} = conn, raw_body, secrets, opts \\ [])
      when is_binary(raw_body) and is_list(secrets) do
    tolerance = Keyword.get(opts, :tolerance, @default_tolerance_seconds)

    unless is_integer(tolerance) and tolerance > 0 do
      raise ArgumentError,
            "Stripe signature tolerance must be a positive integer, got: #{inspect(tolerance)}"
    end

    now = Keyword.get_lazy(opts, :now, fn -> System.system_time(:second) end)

    with [header | _] <- Conn.get_req_header(conn, "stripe-signature"),
         {:ok, timestamp, signatures} <- parse_header(header),
         :ok <- check_timestamp(timestamp, now, tolerance),
         :ok <- match_any_secret(timestamp, raw_body, signatures, secrets) do
      :ok
    else
      [] -> {:error, :missing_signature}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Generates a valid `Stripe-Signature` header value for tests and tooling."
  @spec sign(binary(), String.t(), integer()) :: String.t()
  def sign(raw_body, secret, timestamp \\ System.system_time(:second))
      when is_binary(raw_body) and is_binary(secret) and is_integer(timestamp) do
    digest = compute_v1(timestamp, raw_body, secret)
    "t=#{timestamp},v1=#{digest}"
  end

  @doc "Computes the lowercase hex HMAC-SHA256 `v1` signature for `timestamp` and `raw_body`."
  @spec compute_v1(integer(), binary(), String.t()) :: String.t()
  def compute_v1(timestamp, raw_body, secret)
      when is_integer(timestamp) and is_binary(raw_body) and is_binary(secret) do
    :crypto.mac(:hmac, :sha256, secret, "#{timestamp}.#{raw_body}")
    |> Base.encode16(case: :lower)
  end

  defp parse_header(header) when is_binary(header) do
    {timestamp, signatures} =
      header
      |> String.split(",", trim: true)
      |> Enum.reduce({nil, []}, &parse_header_part/2)

    cond do
      is_nil(timestamp) -> {:error, :invalid_signature}
      signatures == [] -> {:error, :invalid_signature}
      true -> {:ok, timestamp, Enum.reverse(signatures)}
    end
  end

  defp parse_header_part(part, {t_acc, v1_acc}) do
    case String.split(String.trim(part), "=", parts: 2) do
      ["t", value] ->
        {parse_timestamp(value, t_acc), v1_acc}

      ["v1", value] ->
        add_v1_signature(String.trim(value), t_acc, v1_acc)

      # Ignore v0, unsigned debug keys (secret/destination/payload), and unknown keys.
      _other ->
        {t_acc, v1_acc}
    end
  end

  defp add_v1_signature("", t_acc, v1_acc), do: {t_acc, v1_acc}
  defp add_v1_signature(sig, t_acc, v1_acc), do: {t_acc, [sig | v1_acc]}

  defp parse_timestamp(value, nil) do
    case Integer.parse(String.trim(value)) do
      {int, ""} when int > 0 -> int
      _ -> nil
    end
  end

  defp parse_timestamp(_value, existing), do: existing

  defp check_timestamp(timestamp, now, tolerance) do
    if abs(now - timestamp) <= tolerance do
      :ok
    else
      {:error, :stale_timestamp}
    end
  end

  defp match_any_secret(timestamp, raw_body, signatures, secrets) do
    active_secrets = Enum.filter(secrets, &(is_binary(&1) and &1 != ""))

    matched? =
      Enum.any?(active_secrets, fn secret ->
        expected = compute_v1(timestamp, raw_body, secret)
        Enum.any?(signatures, &Plug.Crypto.secure_compare(&1, expected))
      end)

    if matched?, do: :ok, else: {:error, :invalid_signature}
  end
end
