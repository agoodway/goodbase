defmodule GoodBase.Support.RateLimit do
  @moduledoc """
  Database-backed fixed-window rate limits for anonymous support chat sessions
  and messages, keyed by HMAC-SHA256 of client IP and visitor token hash.
  """
  import Ecto.Query

  alias GoodBase.Repo

  @defaults %{
    anonymous_session: %{window_seconds: 3_600, ip_limit: 10},
    anonymous_message: %{window_seconds: 600, ip_limit: 60, visitor_limit: 20}
  }

  @type kind :: :anonymous_session | :anonymous_message

  @doc """
  Takes one unit from the rate-limit window(s) for `kind`.

  Returns `:ok` or `{:error, :rate_limited}` and emits
  `[:goodbase_support, :rate_limit, :rejected]` when rejected.
  """
  @spec check(kind(), String.t() | nil, binary() | nil) :: :ok | {:error, :rate_limited}
  def check(kind, ip, visitor_hash \\ nil)
      when kind in [:anonymous_session, :anonymous_message] do
    limits = limits_for(kind)
    now = DateTime.utc_now(:second)
    window = window_started_at(now, limits.window_seconds)
    _pruned = prune(now, limits.window_seconds)

    buckets =
      []
      |> maybe_add_ip_bucket(kind, ip, limits[:ip_limit])
      |> maybe_add_visitor_bucket(kind, visitor_hash, limits[:visitor_limit])

    Enum.reduce_while(buckets, :ok, fn {bucket, limit}, :ok ->
      case hit(bucket, window, limit) do
        :ok ->
          {:cont, :ok}

        {:error, :rate_limited} ->
          :telemetry.execute(
            [:goodbase_support, :rate_limit, :rejected],
            %{count: 1},
            %{kind: kind}
          )

          {:halt, {:error, :rate_limited}}
      end
    end)
  end

  @doc "Deletes rate-limit rows whose window started before the current cutoff."
  @spec prune(DateTime.t(), pos_integer()) :: non_neg_integer()
  def prune(now \\ DateTime.utc_now(:second), window_seconds \\ 3_600) do
    cutoff = window_started_at(now, window_seconds)

    {count, _} =
      Repo.delete_all(from r in "support_rate_limits", where: r.window_started_at < ^cutoff)

    count
  end

  defp maybe_add_ip_bucket(buckets, kind, ip, limit)
       when is_binary(ip) and ip != "" and is_integer(limit) and limit > 0 do
    digest = :crypto.mac(:hmac, :sha256, secret(), ip)
    bucket = "support:#{kind}:ip:" <> Base.encode16(digest, case: :lower)
    [{bucket, limit} | buckets]
  end

  defp maybe_add_ip_bucket(buckets, _kind, _ip, _limit), do: buckets

  defp maybe_add_visitor_bucket(buckets, kind, visitor_hash, limit)
       when is_binary(visitor_hash) and byte_size(visitor_hash) > 0 and is_integer(limit) and
              limit > 0 do
    bucket = "support:#{kind}:visitor:" <> Base.encode16(visitor_hash, case: :lower)
    [{bucket, limit} | buckets]
  end

  defp maybe_add_visitor_bucket(buckets, _kind, _visitor_hash, _limit), do: buckets

  defp hit(bucket, window, limit) do
    %{rows: [[current]]} =
      Repo.query!(
        """
        INSERT INTO support_rate_limits (id, bucket, window_started_at, count, inserted_at, updated_at)
        VALUES ($1, $2, $3, 1, NOW(), NOW())
        ON CONFLICT (bucket, window_started_at)
        DO UPDATE SET count = support_rate_limits.count + 1, updated_at = NOW()
        RETURNING count
        """,
        [Ecto.UUID.bingenerate(), bucket, window]
      )

    if current > limit, do: {:error, :rate_limited}, else: :ok
  end

  defp window_started_at(now, seconds) do
    unix = div(DateTime.to_unix(now), seconds) * seconds
    DateTime.from_unix!(unix)
  end

  defp limits_for(kind) do
    configured =
      :goodbase_support
      |> Application.get_env(:rate_limits, [])
      |> Keyword.get(kind, [])
      |> Map.new()

    Map.merge(Map.fetch!(@defaults, kind), configured)
  end

  defp secret do
    case Application.get_env(:goodbase_support, :rate_limit_pepper) do
      pepper when is_binary(pepper) and pepper != "" ->
        pepper

      _ ->
        GoodBaseWeb.Endpoint.config(:secret_key_base) ||
          raise ArgumentError,
                "GoodBaseWeb.Endpoint needs :secret_key_base for support rate limits"
    end
  end
end
