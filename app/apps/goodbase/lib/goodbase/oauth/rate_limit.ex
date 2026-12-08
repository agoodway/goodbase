defmodule GoodBase.Oauth.RateLimit do
  @moduledoc """
  Database-backed fixed-window rate limits keyed by HMAC of client IP.
  """

  import Ecto.Query

  alias GoodBase.Repo

  @global_bucket "dcr:global"

  @doc """
  Take one unit from the global and per-IP DCR windows. `ip` is the client IP
  as a string. Deletes the finished windows first (`prune/1`), so the table
  holds only the current window's rows.
  """
  @spec hit_dcr(String.t()) :: :ok | {:error, :rate_limited}
  def hit_dcr(ip) when is_binary(ip) do
    now = DateTime.utc_now(:second)
    window = window_started_at(now)
    ip_bucket = ip_bucket(ip)
    _pruned = prune(now)

    with :ok <- hit(ip_bucket, window, ip_limit()),
         :ok <- hit(@global_bucket, window, global_limit()) do
      :ok
    end
  end

  @doc "Delete rate-limit rows of windows that ended before the one `now` is in."
  @spec prune(DateTime.t()) :: non_neg_integer()
  def prune(now \\ DateTime.utc_now(:second)) do
    cutoff = window_started_at(now)

    {count, _} =
      Repo.delete_all(from r in "oauth_rate_limits", where: r.window_started_at < ^cutoff)

    count
  end

  defp hit(bucket, window, limit) do
    %{rows: [[current]]} =
      Repo.query!(
        """
        INSERT INTO oauth_rate_limits (id, bucket, window_started_at, count, inserted_at, updated_at)
        VALUES ($1, $2, $3, 1, NOW(), NOW())
        ON CONFLICT (bucket, window_started_at)
        DO UPDATE SET count = oauth_rate_limits.count + 1, updated_at = NOW()
        RETURNING count
        """,
        [Ecto.UUID.bingenerate(), bucket, window]
      )

    if current > limit, do: {:error, :rate_limited}, else: :ok
  end

  defp ip_bucket(ip) do
    digest = :crypto.mac(:hmac, :sha256, pepper(), ip)
    "dcr:ip:" <> Base.encode16(digest, case: :lower)
  end

  defp window_started_at(now) do
    seconds = window_seconds()
    unix = div(DateTime.to_unix(now), seconds) * seconds
    DateTime.from_unix!(unix)
  end

  @doc """
  The secret that keys the IP and initial-access-token digests. It comes only
  from the `GoodBase.Oauth` config `:rate_limit_pepper`; there is no fallback.
  """
  @spec pepper() :: String.t()
  def pepper do
    case :goodbase |> Application.fetch_env!(GoodBase.Oauth) |> Keyword.get(:rate_limit_pepper) do
      pepper when is_binary(pepper) and pepper != "" -> pepper
      _missing -> raise ArgumentError, "config :goodbase, GoodBase.Oauth needs :rate_limit_pepper"
    end
  end

  defp window_seconds do
    :goodbase |> Application.fetch_env!(GoodBase.Oauth) |> Keyword.get(:dcr_window_seconds, 3_600)
  end

  defp ip_limit do
    :goodbase |> Application.fetch_env!(GoodBase.Oauth) |> Keyword.get(:dcr_ip_limit, 10)
  end

  defp global_limit do
    :goodbase |> Application.fetch_env!(GoodBase.Oauth) |> Keyword.get(:dcr_global_limit, 100)
  end
end
