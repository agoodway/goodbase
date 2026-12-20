defmodule GoodBase.Settings.Sources.RateLimit do
  @moduledoc """
  App settings for `GoodBase.RateLimit`: the master toggle and the limit and
  window (in seconds) of each upstream rate-limit bucket.
  """
  @behaviour GoodBase.Settings.Source

  alias GoodBase.Settings.Setting

  @buckets [
    {"Login", :login_ip, "Login attempts per IP",
     "POST /users/log-in requests from one IP address.", 20, 300},
    {"Login", :login_email, "Login attempts per email",
     "Password login attempts for one email address.", 10, 300},
    {"Magic links", :magic_link_ip, "Magic-link requests per IP",
     "Magic-link emails requested from one IP.", 20, 900},
    {"Magic links", :magic_link_email, "Magic-link requests per email",
     "Magic-link emails sent to one email address.", 5, 900},
    {"Registration", :registration_ip, "Registrations per IP",
     "Account sign-up attempts from one IP.", 10, 3_600},
    {"Registration", :registration_email, "Registrations per email",
     "Account sign-up attempts for one email address.", 5, 3_600},
    {"Password reset", :password_reset_ip, "Password resets per IP",
     "Password-reset emails requested from one IP.", 20, 900},
    {"Password reset", :password_reset_email, "Password resets per email",
     "Password-reset emails sent to one email address.", 5, 900},
    {"Email confirmation", :confirmation_ip, "Confirmation resends per IP",
     "Email-confirmation links requested from one IP.", 20, 900},
    {"Email confirmation", :confirmation_email, "Confirmation resends per email",
     "Email-confirmation links sent to one email address.", 5, 900},
    {"API & integrations", :api, "API requests per key",
     "Authenticated /api/v1 requests per API key.", 120, 60},
    {"API & integrations", :oauth_token, "OAuth token requests per IP",
     "Requests to /oauth/token, /oauth/revoke and /oauth/introspect from one IP.", 60, 60},
    {"API & integrations", :oauth_token_client, "OAuth token requests per service client",
     "Requests to /oauth/token for one service account OAuth client: attempts from one " <>
       "IP, and separately all requests with the right secret.", 30, 60},
    {"API & integrations", :mcp, "MCP requests per member",
     "Authenticated /accounts/:slug/mcp requests per member.", 120, 60}
  ]

  @bucket_names Enum.map(@buckets, &elem(&1, 1))

  @impl true
  def key, do: "rate_limit"

  @impl true
  def name, do: "Rate limiting"

  @impl true
  def description,
    do: "Master enforcement toggle and per-bucket request limits and counting windows."

  @doc "All bucket names managed through app settings."
  @spec bucket_names() :: [atom()]
  def bucket_names, do: @bucket_names ++ Enum.map(custom_buckets(), &elem(&1, 1))

  defp custom_buckets do
    config = Application.get_env(:goodbase, GoodBase.RateLimit, [])

    for {name, opts} <- Keyword.get(config, :buckets, []),
        name not in @bucket_names,
        is_list(opts),
        Keyword.get(opts, :configurable, true) do
      seconds = opts[:window_seconds] || max(1, div(opts[:scale] || 60_000, 1000))

      {"Application", name,
       opts[:label] || name |> Atom.to_string() |> String.replace("_", " ") |> String.capitalize(),
       opts[:description] || "Requests per identifier.", Keyword.fetch!(opts, :limit), seconds}
    end
  end

  @impl true
  def settings do
    [
      %Setting{
        key: "rate_limit:enabled",
        label: "Enable rate limiting",
        description:
          "Enforce rate limits across login, registration, API, OAuth and MCP endpoints.",
        type: :boolean,
        default: true,
        config: [:goodbase, GoodBase.RateLimit, :enabled],
        env: "RATE_LIMIT_ENABLED"
      }
      | Enum.flat_map(@buckets ++ custom_buckets(), &bucket_settings/1)
    ]
  end

  defp bucket_settings({group, bucket, label, description, default_limit, default_window}) do
    [
      %Setting{
        key: "rate_limit:#{bucket}_limit",
        group: group,
        label: label,
        description: "#{description} Set to 0 to disable this limit.",
        type: :integer,
        default: default_limit,
        config: [:goodbase, GoodBase.RateLimit, :buckets, bucket, :limit],
        min: 0,
        max: 1_000_000
      },
      %Setting{
        key: "rate_limit:#{bucket}_window_seconds",
        group: group,
        label: "#{label} window (seconds)",
        description: "Length of the counting window in seconds.",
        type: :integer,
        default: default_window,
        config: [:goodbase, GoodBase.RateLimit, :buckets, bucket, :window_seconds],
        min: 1,
        max: 86_400
      }
    ]
  end
end
