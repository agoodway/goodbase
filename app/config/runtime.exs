import Config

# config/runtime.exs is executed for all environments, including
# during releases. It is executed after compilation and before the
# system starts, so it is typically used to load production configuration
# and secrets from environment variables or elsewhere. Do not define
# any compile-time configuration in here, as it won't be applied.
# The block below contains prod specific runtime configuration.

local_runtime? =
  config_env() == :dev and is_nil(System.get_env("RELEASE_NAME")) and
    System.get_env("GOODBASE_RUNTIME") == "1"

runtime_history? = local_runtime? and System.get_env("GOODBASE_RUNTIME_HISTORY") == "1"

# Load .env files for development and test. In production the deployment
# platform sets the environment. Files are read from the umbrella root, and a
# variable already set in the shell wins over every file. The files copy their
# values into the system environment, so the database settings below compare
# the shell's DATABASE_URL, read first, with the file that supplied BRANCH_DB.
shell_database_url = System.get_env("DATABASE_URL")

branch_db_file =
  if config_env() in [:dev, :test] do
    umbrella_root = Path.expand("..", __DIR__)

    sourced =
      [".env", ".env.local", ".env.#{config_env()}", ".env.#{config_env()}.local"]
      |> Enum.map(&Path.join(umbrella_root, &1))
      |> Enum.filter(&File.exists?/1)
      |> Enum.flat_map(fn file ->
        case Dotenvy.source(file) do
          {:ok, vars} -> [{file, vars}]
          _ -> []
        end
      end)

    branch_db_file =
      if is_nil(System.get_env("BRANCH_DB")) do
        sourced
        |> Enum.filter(fn {_file, vars} -> Map.has_key?(vars, "BRANCH_DB") end)
        |> List.last({nil, %{}})
        |> elem(0)
      end

    sourced
    |> Enum.reduce(%{}, fn {_file, vars}, acc -> Map.merge(acc, vars) end)
    |> Map.drop(~w(GOODBASE_RUNTIME GOODBASE_RUNTIME_HISTORY))
    |> Enum.each(fn {key, value} ->
      if is_nil(System.get_env(key)), do: System.put_env(key, value)
    end)

    branch_db_file
  end

config :goodbase, :workload_selector, System.get_env("GOODBASE_WORKLOADS")

for {key, variable} <- [
      provider_ceiling_ms: "GOODBASE_PROVIDER_CEILING_MS",
      provider_deadline_ms: "GOODBASE_PROVIDER_DEADLINE_MS",
      host_shutdown_ms: "GOODBASE_HOST_SHUTDOWN_MS"
    ],
    value = System.get_env(variable) do
  config :goodbase, GoodBase.Plugins.Runtime, [{key, String.to_integer(value)}]
end

if config_env() == :test do
  for {key, feature, module} <- [
        {:extra_hook_sources, :support, GoodBase.Support.Lifecycle},
        {:extra_hook_sources, :realtime, GoodBase.Realtime},
        {:extra_permission_features, :search, GoodBase.Search.PaidPermissions},
        {:extra_settings_sources, :issues, GoodBase.Issues.SettingsSource}
      ],
      Application.get_env(:goodbase, key, [])[feature] == module,
      not Code.ensure_loaded?(module) do
    config :goodbase, key, [{feature, false}]
  end
end

# Releases load the specifications of packaged dependencies independently of
# the umbrella selection. A retained, excluded dependency must stay dormant.
runtime_app? = fn app ->
  app in Application.get_env(:goodbase, :active_apps, []) or
    (Application.spec(app) != nil and
       Enum.any?(
         GoodBase.DomainExtensions.entries(GoodBase.Plugins, :admitted, :extra_plugins),
         &match?(%{app: ^app}, &1)
       ))
end

# Dev and test databases. A workie worktree saves BRANCH_DB in its local env
# files (scripts/setup_branch_db.sh) and gets goodbase_<branch>_dev and
# goodbase_<branch>_test. Without BRANCH_DB, DATABASE_URL (set in .env.dev)
# picks the dev database and test keeps the one from config/test.exs.
if config_env() in [:dev, :test] do
  branch_db =
    case System.get_env("BRANCH_DB") do
      "" -> nil
      value -> value
    end

  if branch_db && !Regex.match?(~r/\A[a-zA-Z0-9_]{1,24}\z/, branch_db) do
    raise ArgumentError, "BRANCH_DB must be 1 to 24 letters, digits or underscores"
  end

  database_url = System.get_env("DATABASE_URL")

  cond do
    branch_db && config_env() == :test ->
      config :goodbase, GoodBase.Repo,
        database: "goodbase_#{branch_db}_test#{System.get_env("MIX_TEST_PARTITION")}"

    # A saved BRANCH_DB would silently beat a DATABASE_URL set for one command,
    # such as mix ecto.drop on a scratch database. Name the URL's database
    # without its credentials.
    branch_db && branch_db_file && shell_database_url not in [nil, ""] ->
      url = URI.parse(shell_database_url)
      url_db = String.trim_leading(url.path || "", "/")
      file = Path.relative_to_cwd(branch_db_file)

      raise ArgumentError, """
      DATABASE_URL in the shell names the database #{inspect(url_db)} on #{url.host}, \
      but BRANCH_DB=#{branch_db} in #{file} names goodbase_#{branch_db}_dev, and BRANCH_DB wins.
      Nothing ran. Choose one:

        * unset DATABASE_URL to use goodbase_#{branch_db}_dev
        * set BRANCH_DB= for this command to use #{inspect(url_db)}: BRANCH_DB= DATABASE_URL=... mix ...
      """

    # No :url here: Ecto lets a URL override :database.
    branch_db ->
      config :goodbase, GoodBase.Repo, database: "goodbase_#{branch_db}_dev"

    config_env() == :dev and database_url not in [nil, ""] ->
      config :goodbase, GoodBase.Repo, url: database_url

    true ->
      :ok
  end
end

# Feature flags accept only "true" or "false". An unset or empty variable
# returns nil so the compile-time default stands.
env_flag = fn name ->
  case System.get_env(name) do
    value when value in [nil, ""] -> nil
    "true" -> true
    "false" -> false
    other -> raise ArgumentError, "#{name} must be true or false, got: #{inspect(other)}"
  end
end

# Debug log
debug_log_retention_days =
  case System.get_env("DEBUG_LOG_RETENTION_DAYS") do
    value when value in [nil, ""] ->
      30

    value ->
      case Integer.parse(value) do
        {days, ""} when days > 0 ->
          days

        _other ->
          raise ArgumentError,
                "DEBUG_LOG_RETENTION_DAYS must be a positive whole number, got: #{inspect(value)}"
      end
  end

config :goodbase, GoodBase.DebugLog, retention_days: debug_log_retention_days

debug_log_enabled = env_flag.("DEBUG_LOG_ENABLED")

if is_boolean(debug_log_enabled) do
  config :goodbase, GoodBase.DebugLog, enabled: debug_log_enabled
end

# Cache
cache_enabled = env_flag.("CACHE_ENABLED")

if is_boolean(cache_enabled) do
  config :goodbase, :cache_enabled, cache_enabled
end

# Setup checklist background recheck. Setting the variable locks
# setup:recheck_interval_minutes on /admin/settings.
case System.get_env("GOODBASE_SETUP_RECHECK_MINUTES") do
  value when value in [nil, ""] ->
    :ok

  value ->
    case Integer.parse(value) do
      {minutes, ""} when minutes in 0..1440 ->
        config :goodbase, GoodBase.Setup, recheck_interval_minutes: minutes

      _other ->
        raise ArgumentError,
              "GOODBASE_SETUP_RECHECK_MINUTES must be a whole number from 0 to 1440, got: #{inspect(value)}"
    end
end

# Metrics
telemetry_enabled = env_flag.("TELEMETRY_ENABLED")

if is_boolean(telemetry_enabled) do
  config :goodbase_web, GoodBaseWeb.Telemetry, enabled: telemetry_enabled
end

# Rate limiting
rate_limit_enabled = env_flag.("RATE_LIMIT_ENABLED")

if is_boolean(rate_limit_enabled) do
  config :goodbase, GoodBase.RateLimit, enabled: rate_limit_enabled
end

# Authentication options (GoodBase.Auth). Setting any AUTH_* variable locks that
# toggle in /admin/settings.
auth_opts =
  [
    magic_link_enabled: env_flag.("AUTH_MAGIC_LINK_ENABLED"),
    password_enabled: env_flag.("AUTH_PASSWORD_ENABLED"),
    registration_enabled: env_flag.("AUTH_REGISTRATION_ENABLED"),
    require_email_confirmation: env_flag.("AUTH_REQUIRE_EMAIL_CONFIRMATION")
  ]
  |> Enum.reject(fn {_k, v} -> is_nil(v) end)

if auth_opts != [] do
  config :goodbase, GoodBase.Auth, auth_opts
end

# Mailer. An unset or empty variable returns nil.
env_value = fn name ->
  case System.get_env(name) do
    value when value in [nil, ""] -> nil
    value -> value
  end
end

mailer_env! = fn name ->
  env_value.(name) ||
    raise ArgumentError,
          "#{name} is required for MAILER_ADAPTER=#{System.get_env("MAILER_ADAPTER")}"
end

if from_name = env_value.("MAIL_FROM_NAME") do
  config :goodbase, GoodBase.Mailer, from_name: from_name
end

if from_address = env_value.("MAIL_FROM") do
  config :goodbase, GoodBase.Mailer, from_address: from_address
end

# MAILER_ADAPTER picks where email goes. Unset, dev keeps the Local adapter
# (/dev/mailbox) and prod raises. Test ignores it and keeps the Test adapter.
mailer_api_adapters = %{
  "brevo" => Swoosh.Adapters.Brevo,
  "mailgun" => Swoosh.Adapters.Mailgun,
  "postmark" => Swoosh.Adapters.Postmark,
  "resend" => Swoosh.Adapters.Resend,
  "sendgrid" => Swoosh.Adapters.Sendgrid
}

if config_env() != :test do
  prod? = config_env() == :prod

  case env_value.("MAILER_ADAPTER") do
    nil when prod? ->
      raise """
      environment variable MAILER_ADAPTER is missing.
      Set it to disabled, smtp, #{mailer_api_adapters |> Map.keys() |> Enum.join(", ")}.
      """

    nil ->
      :ok

    "disabled" ->
      config :goodbase, GoodBase.Mailer,
        adapter: Swoosh.Adapters.Logger,
        log_full_email: false

    "local" when prod? ->
      raise ArgumentError, "MAILER_ADAPTER=local is for development; production stores no mail"

    "local" ->
      config :goodbase, GoodBase.Mailer, adapter: Swoosh.Adapters.Local

    "smtp" ->
      host = mailer_env!.("SMTP_HOST")
      ssl = env_flag.("SMTP_SSL") == true

      port =
        case env_value.("SMTP_PORT") do
          nil ->
            if ssl, do: 465, else: 587

          value ->
            case Integer.parse(value) do
              {port, ""} when port in 1..65_535 -> port
              _ -> raise ArgumentError, "SMTP_PORT must be a port number, got: #{inspect(value)}"
            end
        end

      verify_peer = [
        verify: :verify_peer,
        cacerts: :public_key.cacerts_get(),
        server_name_indication: String.to_charlist(host),
        depth: 99,
        customize_hostname_check: [
          match_fun: :public_key.pkix_verify_hostname_match_fun(:https)
        ]
      ]

      username = env_value.("SMTP_USERNAME")

      # SMTP_SSL=true is implicit TLS (port 465). Otherwise STARTTLS is required
      # unless SMTP_TLS=false, for a local relay such as Mailpit.
      # The adapter rejects a nil username or password, so unset ones are left out.
      config :goodbase,
             GoodBase.Mailer,
             Enum.reject(
               [
                 adapter: Swoosh.Adapters.SMTP,
                 relay: host,
                 port: port,
                 username: username,
                 password: env_value.("SMTP_PASSWORD"),
                 auth: if(username, do: :always, else: :never),
                 ssl: ssl,
                 tls: if(env_flag.("SMTP_TLS") == false, do: :never, else: :always),
                 sockopts: if(ssl, do: verify_peer, else: []),
                 tls_options: if(ssl, do: [], else: verify_peer)
               ],
               fn {_key, value} -> is_nil(value) end
             )

    name when is_map_key(mailer_api_adapters, name) ->
      config :goodbase, GoodBase.Mailer,
        adapter: Map.fetch!(mailer_api_adapters, name),
        api_key: mailer_env!.("MAILER_API_KEY"),
        base_url: env_value.("MAILER_BASE_URL")

      if name == "mailgun" do
        config :goodbase, GoodBase.Mailer, domain: mailer_env!.("MAILER_DOMAIN")
      end

      # Dev turns the API client off for the Local adapter.
      config :swoosh, :api_client, Swoosh.ApiClient.Req

    other ->
      raise ArgumentError,
            "MAILER_ADAPTER must be disabled, local, smtp, " <>
              "#{mailer_api_adapters |> Map.keys() |> Enum.join(", ")}, got: #{inspect(other)}"
  end
end

# Audit log (GoodBase.Audit). Off until both are set; tests set their own.
if config_env() != :test do
  config :goodbase, GoodBase.Audit,
    api_key: env_value.("GOODAUDIT_API_KEY"),
    base_url: env_value.("GOODAUDIT_URL")
end

# File storage (GoodBase.Storage). Credentials stay strictly in env vars.
# Non-secret routing and limits can also be tuned in /admin/settings unless
# locked by their env var here.
if config_env() != :test do
  storage_int = fn name, min, max ->
    case env_value.(name) do
      nil ->
        nil

      raw ->
        case Integer.parse(raw) do
          {n, ""} when n >= min and n <= max ->
            n

          _other ->
            raise ArgumentError,
                  "#{name} must be a whole number between #{min} and #{max}, got: #{inspect(raw)}"
        end
    end
  end

  storage_provider = env_value.("STORAGE_PROVIDER")
  storage_cloud? = storage_provider in ~w(s3 r2 tigris custom)

  if storage_provider && storage_provider not in ~w(local s3 r2 tigris custom) do
    raise ArgumentError,
          "STORAGE_PROVIDER must be local, s3, r2, tigris, or custom, got: #{inspect(storage_provider)}"
  end

  storage_access_key_id =
    env_value.("STORAGE_ACCESS_KEY_ID") || env_value.("AWS_ACCESS_KEY_ID")

  storage_secret_access_key =
    env_value.("STORAGE_SECRET_ACCESS_KEY") || env_value.("AWS_SECRET_ACCESS_KEY")

  storage_bucket = env_value.("STORAGE_BUCKET") || env_value.("BUCKET_NAME")
  storage_region = env_value.("STORAGE_REGION") || env_value.("AWS_REGION")
  storage_endpoint = env_value.("STORAGE_ENDPOINT") || env_value.("AWS_ENDPOINT_URL_S3")
  storage_r2_account_id = env_value.("STORAGE_R2_ACCOUNT_ID")

  if config_env() == :prod and storage_cloud? do
    unless storage_access_key_id && storage_secret_access_key do
      raise ArgumentError,
            "STORAGE_ACCESS_KEY_ID and STORAGE_SECRET_ACCESS_KEY (or AWS_*) are required for STORAGE_PROVIDER=#{storage_provider}"
    end

    unless storage_bucket do
      raise ArgumentError,
            "STORAGE_BUCKET (or BUCKET_NAME) is required for STORAGE_PROVIDER=#{storage_provider}"
    end

    if storage_provider == "r2" and is_nil(storage_endpoint) and is_nil(storage_r2_account_id) do
      raise ArgumentError,
            "STORAGE_R2_ACCOUNT_ID or STORAGE_ENDPOINT is required for STORAGE_PROVIDER=r2"
    end

    if storage_provider == "custom" and is_nil(storage_endpoint) do
      raise ArgumentError,
            "STORAGE_ENDPOINT is required for STORAGE_PROVIDER=custom"
    end
  end

  storage_opts =
    [
      enabled: env_flag.("STORAGE_ENABLED"),
      provider: storage_provider,
      direct_uploads: env_flag.("STORAGE_DIRECT_UPLOADS"),
      bucket: storage_bucket,
      region: storage_region,
      endpoint: storage_endpoint,
      public_url: env_value.("STORAGE_PUBLIC_URL"),
      key_prefix: env_value.("STORAGE_KEY_PREFIX"),
      path_style: env_flag.("STORAGE_PATH_STYLE"),
      max_file_size_mb: storage_int.("STORAGE_MAX_FILE_SIZE_MB", 1, 500),
      signed_url_ttl_seconds: storage_int.("STORAGE_SIGNED_URL_TTL_SECONDS", 30, 604_800),
      upload_url_ttl_seconds: storage_int.("STORAGE_UPLOAD_URL_TTL_SECONDS", 30, 3_600),
      access_key_id: storage_access_key_id,
      secret_access_key: storage_secret_access_key,
      security_token: env_value.("AWS_SESSION_TOKEN"),
      r2_account_id: storage_r2_account_id,
      local_root: env_value.("STORAGE_LOCAL_ROOT")
    ]
    |> Enum.reject(fn {_k, v} -> is_nil(v) end)

  if storage_opts != [] do
    config :goodbase, GoodBase.Storage, storage_opts
  end
end

# Issues (apps/goodbase_issues). Local /admin/errors works without cloud vars;
# cloud forwarding turns on when API URL, API key and project id are all set.
if config_env() != :test do
  issues_local_enabled = env_flag.("ISSUES_LOCAL_ENABLED")

  if is_boolean(issues_local_enabled) do
    config :goodbase_issues, local_enabled: issues_local_enabled
  end

  issues_browser_enabled = env_flag.("ISSUES_BROWSER_ENABLED")

  if is_boolean(issues_browser_enabled) do
    config :goodbase_issues, browser_enabled: issues_browser_enabled
  end

  issues_cloud_enabled = env_flag.("ISSUES_CLOUD_ENABLED")

  if is_boolean(issues_cloud_enabled) do
    config :goodbase_issues, cloud_enabled: issues_cloud_enabled
  end

  case env_value.("ISSUES_RETENTION_DAYS") do
    nil ->
      :ok

    value ->
      case Integer.parse(value) do
        {days, ""} when days > 0 ->
          config :goodbase_issues, retention_days: days

        _other ->
          raise ArgumentError,
                "ISSUES_RETENTION_DAYS must be a positive whole number, got: #{inspect(value)}"
      end
  end

  if api_url = env_value.("GOODISSUES_API_URL") do
    config :goodbase_issues, api_url: api_url
  end

  if api_key = env_value.("GOODISSUES_API_KEY") do
    config :goodbase_issues, api_key: api_key
  end

  if project_id = env_value.("GOODISSUES_PROJECT_ID") do
    config :goodbase_issues, project_id: project_id
  end
end

# Support (apps/goodbase_support). Only sets keys when their env vars are
# present so compile-time defaults stand and removing the app leaves no error.
if admin_alert_email = env_value.("SUPPORT_ADMIN_ALERT_EMAIL") do
  config :goodbase_support, admin_alert_email: admin_alert_email
end

support_bot_enabled = env_flag.("SUPPORT_BOT_ENABLED")

if is_boolean(support_bot_enabled) do
  config :goodbase_support, bot_enabled: support_bot_enabled
end

xai_api_key = env_value.("XAI_API_KEY")

if xai_api_key do
  config :goodbase_support, responder: [api_key: xai_api_key]
end

# Payments (apps/goodbase_payments). Only sets keys when the app is active and
# their env vars are present so compile-time defaults stand.
if runtime_app?.(:goodbase_payments) do
  if stripe_secret_key = env_value.("STRIPE_SECRET_KEY") do
    config :goodbase_payments, GoodBase.Payments.Stripe.Client, secret_key: stripe_secret_key
  end

  if stripe_api_version = env_value.("STRIPE_API_VERSION") do
    config :goodbase_payments, GoodBase.Payments.Stripe.Client, api_version: stripe_api_version
  end
end

# Single source for non-test boots (dev, prod, releases). Omitted in test so
# GoodBase.Application does not start PgFlow workers.
if config_env() != :test do
  config :goodbase, PgFlow,
    repo: GoodBase.Repo,
    jobs: [
      GoodBase.Notifications.DeliverJob,
      GoodBase.Notifications.SweepJob,
      GoodBase.Notifications.RetentionJob,
      GoodBase.Notifications.DigestJob,
      GoodBase.Notifications.SendDigestJob,
      GoodBase.Audit.DeliverJob,
      GoodBase.Hooks.DeliverJob,
      GoodBase.Storage.CleanupPendingJob,
      GoodBase.Storage.PurgeDeletedJob,
      GoodBase.Durex.PruneExpiredJob,
      GoodBase.AccountProfiles.Alerts.Job,
      GoodBase.DataMigration.Job,
      GoodBase.Spending.SweepJob,
      GoodBase.Spending.ReconcileJob,
      GoodBase.Spending.AlertJob,
      GoodBase.PgFlow.PruneJob,
      GoodBase.Setup.RecheckJob
    ],
    flows: [],
    max_concurrency: 10,
    signal_strategy: :notify
end

# Comma-separated environment variable parsed into trimmed, non-empty strings.
env_list = fn name ->
  name
  |> System.get_env()
  |> to_string()
  |> String.trim()
  |> String.split(",", trim: true)
  |> Enum.map(&String.trim/1)
  |> Enum.reject(&(&1 == ""))
end

# MCP server. Unset or blank variables mean any host and no extra origins.
config :goodbase, GoodBase.MCP,
  allowed_hosts:
    (case env_list.("MCP_ALLOWED_HOSTS") do
       [] -> :any
       hosts -> hosts
     end),
  allowed_origins: env_list.("MCP_ALLOWED_ORIGINS")

# Horde cluster node validation. Unset or blank leaves compile-time config intact.
if config_env() != :test do
  case env_list.("CLUSTER_TRUSTED_SUFFIXES") do
    [] -> :ok
    suffixes -> config :goodbase, GoodBase.Horde, trusted_suffixes: suffixes
  end

  durex_enabled = env_flag.("DUREX_ENABLED")

  if is_boolean(durex_enabled) do
    config :goodbase, GoodBase.Durex, enabled: durex_enabled
  end
end

# OAuth, read in every environment. The introspection client is optional: set
# both OAUTH_INTROSPECTION_CLIENT_ID (a UUID) and _SECRET to provision it.
# OAUTH_EXTRA_DCR_REDIRECTS adds comma-separated redirect URIs to the dynamic
# registration allowlist.
config :goodbase, GoodBase.Oauth,
  introspection_client_id: System.get_env("OAUTH_INTROSPECTION_CLIENT_ID"),
  introspection_client_secret: System.get_env("OAUTH_INTROSPECTION_CLIENT_SECRET"),
  runtime_dcr_redirects:
    System.get_env("OAUTH_EXTRA_DCR_REDIRECTS", "")
    |> String.split(",", trim: true)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))

for {name, key} <- [
      {"OAUTH_ACCESS_TOKEN_TTL_SECONDS", :access_token_ttl_seconds},
      {"OAUTH_REFRESH_TOKEN_TTL_SECONDS", :refresh_token_ttl_seconds},
      {"OAUTH_SERVICE_TOKEN_TTL_SECONDS", :service_token_ttl_seconds}
    ],
    value = env_value.(name) do
  case Integer.parse(value) do
    {seconds, ""} when seconds > 0 ->
      config :goodbase, GoodBase.Oauth, [{key, seconds}]

    _other ->
      raise ArgumentError, "#{name} must be a positive whole number, got: #{inspect(value)}"
  end
end

dcr_allow_any_https = env_flag.("OAUTH_DCR_ALLOW_ANY_HTTPS")

if is_boolean(dcr_allow_any_https) do
  config :goodbase, GoodBase.Oauth, dcr_allow_any_https: dcr_allow_any_https
end

config :goodbase_web, GoodBaseWeb.Endpoint,
  http: [port: String.to_integer(System.get_env("PORT", "4000"))]

if System.get_env("PHX_SERVER") in ~w(true 1) do
  config :goodbase_web, GoodBaseWeb.Endpoint, server: true
end

if config_env() == :dev do
  # Absolute URLs (magic links, OAuth issuer) use the Endpoint :url. PHX_HOST
  # makes dev emit the public name when the app runs behind a remote host.
  http_port = String.to_integer(System.get_env("PORT", "4000"))
  phx_host = System.get_env("PHX_HOST")
  remote_host? = is_binary(phx_host) and phx_host not in ["", "localhost"]
  url_host = if remote_host?, do: phx_host, else: "localhost"
  url_scheme = if remote_host?, do: System.get_env("PHX_SCHEME") || "https", else: "http"
  explicit_url_port = System.get_env("PHX_URL_PORT")

  url_port =
    cond do
      not remote_host? -> http_port
      explicit_url_port in [nil, ""] and url_scheme == "https" -> 443
      explicit_url_port in [nil, ""] -> http_port
      true -> String.to_integer(explicit_url_port)
    end

  issuer =
    cond do
      url_scheme == "https" and url_port == 443 -> "https://#{url_host}"
      url_scheme == "http" and url_port == 80 -> "http://#{url_host}"
      true -> "#{url_scheme}://#{url_host}:#{url_port}"
    end

  config :boruta, Boruta.Oauth, issuer: issuer

  config :goodbase, GoodBase.Oauth, issuer: issuer

  config :goodbase_web, GoodBaseWeb.Endpoint,
    url: [host: url_host, port: url_port, scheme: url_scheme]

  extra_live_reload_patterns =
    :goodbase_web
    |> Application.get_env(:extra_live_reload_patterns, [])
    |> List.wrap()

  # Reload browser tabs when matching files change.
  config :goodbase_web, GoodBaseWeb.Endpoint,
    live_reload: [
      web_console_logger: true,
      patterns:
        [
          # Static assets, except user uploads
          ~r"priv/static/(?!uploads/).*\.(js|css|png|jpeg|jpg|gif|svg)$"E,
          # Gettext translations
          ~r"priv/gettext/.*\.po$"E,
          # Router, Controllers, LiveViews and LiveComponents
          ~r"lib/goodbase_web/router\.ex$"E,
          ~r"lib/goodbase_web/(controllers|live|components)/.*\.(ex|heex)$"E,
          ~r"(^|/)apps/(?!goodbase_web/)[^/]+/lib/.*\.(ex|heex)$"E
        ] ++ extra_live_reload_patterns
    ]
end

if config_env() == :prod do
  # Comma-separated web origins allowed to call the API from a browser,
  # such as "https://app.example.com,https://admin.example.com".
  config :goodbase_web,
         :cors_origins,
         System.get_env("CORS_ORIGINS", "")
         |> String.split(",", trim: true)
         |> Enum.map(&String.trim/1)

  database_url =
    System.get_env("DATABASE_URL") ||
      raise """
      environment variable DATABASE_URL is missing.
      For example: ecto://USER:PASS@HOST/DATABASE
      """

  maybe_ipv6 = if System.get_env("ECTO_IPV6") in ~w(true 1), do: [:inet6], else: []

  config :goodbase, GoodBase.Repo,
    # ssl: true,
    url: database_url,
    pool_size: String.to_integer(System.get_env("POOL_SIZE") || "10"),
    # For machines with several cores, consider starting multiple pools of `pool_size`
    # pool_count: 4,
    socket_options: maybe_ipv6

  # The secret key base is used to sign/encrypt cookies and other secrets.
  # A default value is used in config/dev.exs and config/test.exs but you
  # want to use a different value for prod and you most likely don't want
  # to check this value into version control, so we use an environment
  # variable instead.
  secret_key_base =
    System.get_env("SECRET_KEY_BASE") ||
      raise """
      environment variable SECRET_KEY_BASE is missing.
      You can generate one by calling: mix phx.gen.secret
      """

  # Signs GoodAnalytics' referral cookie and hashes its API keys
  # (apps/goodbase_analytics).
  if Application.spec(:goodbase_analytics) != nil do
    config :good_analytics,
      api_key_secret:
        System.get_env("GA_API_KEY_SECRET") ||
          raise("""
          environment variable GA_API_KEY_SECRET is missing.
          You can generate one by calling: mix phx.gen.secret
          """)
  end

  host = System.get_env("PHX_HOST") || "example.com"

  config :goodbase_web, GoodBaseWeb.Endpoint,
    url: [host: host, port: 443, scheme: "https"],
    http: [
      # Enable IPv6 and bind on all interfaces.
      # Set it to  {0, 0, 0, 0, 0, 0, 0, 1} for local network only access.
      ip: {0, 0, 0, 0, 0, 0, 0, 0}
    ],
    secret_key_base: secret_key_base

  # The OAuth issuer is this app's public URL. MCP tokens are bound to
  # <issuer>/accounts/<slug>/mcp, so it must be the URL clients connect to.
  issuer = System.get_env("OAUTH_ISSUER") || "https://#{host}"

  config :boruta, Boruta.Oauth, issuer: issuer

  config :goodbase, GoodBase.Oauth,
    issuer: issuer,
    provision_local_client: System.get_env("OAUTH_PROVISION_LOCAL_CLIENT") == "true",
    dcr_initial_access_token: System.get_env("OAUTH_DCR_INITIAL_ACCESS_TOKEN"),
    rate_limit_pepper: System.get_env("OAUTH_RATE_LIMIT_PEPPER") || secret_key_base

  responder_module =
    :goodbase_support
    |> Application.get_env(:responder, [])
    |> Keyword.get(:module)

  if support_bot_enabled == true and responder_module == GoodBase.Support.Responders.Grok and
       is_nil(xai_api_key) do
    raise """
    environment variable XAI_API_KEY is missing.
    Set it when SUPPORT_BOT_ENABLED=true with GoodBase.Support.Responders.Grok.
    """
  end

  # ## Using releases
  #
  # If you are doing OTP releases, you need to instruct Phoenix
  # to start each relevant endpoint:
  #
  #     config :goodbase_web, GoodBaseWeb.Endpoint, server: true
  #
  # Then you can assemble a release by calling `mix release`.
  # See `mix help release` for more information.

  # ## SSL Support
  #
  # To get SSL working, you will need to add the `https` key
  # to your endpoint configuration:
  #
  #     config :goodbase_web, GoodBaseWeb.Endpoint,
  #       https: [
  #         ...,
  #         port: 443,
  #         cipher_suite: :strong,
  #         keyfile: System.get_env("SOME_APP_SSL_KEY_PATH"),
  #         certfile: System.get_env("SOME_APP_SSL_CERT_PATH")
  #       ]
  #
  # The `cipher_suite` is set to `:strong` to support only the
  # latest and more secure SSL ciphers. This means old browsers
  # and clients may not be supported. You can set it to
  # `:compatible` for wider support.
  #
  # `:keyfile` and `:certfile` expect an absolute path to the key
  # and cert in disk or a relative path inside priv, for example
  # "priv/ssl/server.key". For all supported SSL configuration
  # options, see https://plug.hexdocs.pm/Plug.SSL.html#configure/1
  #
  # We also recommend setting `force_ssl` in your config/prod.exs,
  # ensuring no data is ever sent via http, always redirecting to https:
  #
  #     config :goodbase_web, GoodBaseWeb.Endpoint,
  #       force_ssl: [hsts: true]
  #
  # Check `Plug.SSL` for all available options in `force_ssl`.

  # Accepts a single DNS query ("myapp.internal") or comma-separated entries,
  # each optionally prefixed with "basename=" for cross-basename discovery
  # ("web=web.internal,worker=worker.internal").
  dns_cluster_query =
    case env_list.("DNS_CLUSTER_QUERY") do
      [] ->
        nil

      entries ->
        parsed =
          Enum.map(entries, fn entry ->
            case String.split(entry, "=", parts: 2) do
              [basename, query] ->
                basename = String.trim(basename)
                query = String.trim(query)

                if basename == "" or query == "" do
                  raise ArgumentError,
                        "DNS_CLUSTER_QUERY entry #{inspect(entry)} must be a query or basename=query"
                end

                {basename, query}

              [query] ->
                query
            end
          end)

        case parsed do
          [single] when is_binary(single) -> single
          list -> list
        end
    end

  config :goodbase, :dns_cluster_query, dns_cluster_query
end

# Uses Config.Reader.read!/2 because Elixir disables import_config/1 when
# evaluating runtime.exs in Mix and OTP releases.
# During `GOODBASE_OFFLINE_PLAN=1`, user_app.runtime.exs is still evaluated so
# host drain/shutdown budgets stay in sync with live boots; product runtime
# snippets should guard secret fetches with `System.get_env("GOODBASE_OFFLINE_PLAN") != "1"`.
user_app_runtime_config = Path.expand("user_app.runtime.exs", __DIR__)

if System.get_env("GOODBASE_SKIP_USER_RUNTIME") != "1" and File.exists?(user_app_runtime_config) do
  for {app, entries} <-
        Config.Reader.read!(user_app_runtime_config,
          env: config_env(),
          target: config_target(),
          imports: :disabled
        ) do
    config app, entries
  end
end

if runtime_app?.(:goodbase_runtime) do
  config :goodbase_runtime, local_enabled: local_runtime?, history_enabled: runtime_history?
end
