defmodule GoodBase.Support.RateLimit do
  @moduledoc """
  Limits on anonymous support chat sessions, messages and attachments, per
  client IP and per visitor token hash, counted by `GoodBase.RateLimit`.

  Change a limit or window in config. A limit of `0` turns that limit off:

      config :goodbase_support, :rate_limits,
        anonymous_message: [window_seconds: 600, ip_limit: 60, visitor_limit: 20]

  `RATE_LIMIT_ENABLED` and the toggle at `/admin/settings` apply here too.
  """

  alias GoodBase.RateLimit

  @defaults %{
    anonymous_session: %{window_seconds: 3_600, ip_limit: 10},
    anonymous_message: %{window_seconds: 600, ip_limit: 60, visitor_limit: 20},
    anonymous_attachment: %{window_seconds: 3_600, ip_limit: 20, visitor_limit: 10}
  }

  # Each kind's `GoodBase.RateLimit` buckets: {per visitor, per IP}.
  @buckets %{
    anonymous_session: {:support_session_visitor, :support_session_ip},
    anonymous_message: {:support_message_visitor, :support_message_ip},
    anonymous_attachment: {:support_attachment_visitor, :support_attachment_ip}
  }

  @type kind :: :anonymous_session | :anonymous_message | :anonymous_attachment

  @doc """
  Takes one unit from the rate-limit window(s) for `kind`.

  Returns `:ok` or `{:error, :rate_limited}` and emits
  `[:goodbase_support, :rate_limit, :rejected]` when rejected.
  """
  @spec check(kind(), String.t() | nil, binary() | nil) :: :ok | {:error, :rate_limited}
  def check(kind, ip, visitor_hash \\ nil) when is_map_key(@buckets, kind) do
    limits = limits_for(kind)
    {visitor_bucket, ip_bucket} = Map.fetch!(@buckets, kind)

    with :ok <- hit(visitor_bucket, encode(visitor_hash), limits[:visitor_limit], limits),
         :ok <- hit(ip_bucket, ip, limits[:ip_limit], limits) do
      :ok
    else
      {:deny, _retry_after_ms} ->
        :telemetry.execute(
          [:goodbase_support, :rate_limit, :rejected],
          %{count: 1},
          %{kind: kind}
        )

        {:error, :rate_limited}
    end
  end

  defp hit(bucket, identifier, limit, %{window_seconds: seconds})
       when is_integer(limit) and limit > 0 do
    RateLimit.check_all([{bucket, identifier}], scale: seconds * 1_000, limit: limit)
  end

  defp hit(_bucket, _identifier, _limit, _limits), do: :ok

  defp encode(nil), do: nil
  defp encode(visitor_hash), do: Base.encode16(visitor_hash, case: :lower)

  defp limits_for(kind) do
    configured =
      :goodbase_support
      |> Application.get_env(:rate_limits, [])
      |> Keyword.get(kind, [])
      |> Map.new()

    Map.merge(Map.fetch!(@defaults, kind), configured)
  end
end
