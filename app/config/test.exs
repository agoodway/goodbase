import Config

unless Code.ensure_loaded?(GoodBase.UmbrellaApps) do
  Code.require_file("../umbrella_apps.exs", __DIR__)
end

active_apps = GoodBase.UmbrellaApps.active_apps(Path.expand("..", __DIR__))
app_enabled? = &(&1 in active_apps)

# GoodBase.Release.Protocol embeds this label when it compiles, which happens
# after Mix loads this file. Set GOODBASE_BUILD_ID= (empty) for an unlabeled build.
if app_enabled?.(:goodbase_runtime) and is_nil(System.get_env("GOODBASE_BUILD_ID")) do
  System.put_env("GOODBASE_BUILD_ID", "test-build")
end

# Records each test tagged with a unit and outcome for mix goodbase.units.
config :ex_unit, formatters: [ExUnit.CLIFormatter, GoodBase.Features.ResultsFormatter]

# Only in tests, remove the complexity from the password hashing algorithm
config :bcrypt_elixir, :log_rounds, 1

# Configure your database
#
# The MIX_TEST_PARTITION environment variable can be used
# to provide built-in test partitioning in CI environment.
# Run `mix help test` for more information.
config :goodbase, GoodBase.Repo,
  username: "postgres",
  password: "postgres",
  hostname: "localhost",
  database: "goodbase_test#{System.get_env("MIX_TEST_PARTITION")}",
  pool: Ecto.Adapters.SQL.Sandbox,
  # Live worker and lease tests hold several connections at once, even on small machines.
  pool_size: max(System.schedulers_online() * 2, 12)

# Workers that tests start must not also start the migrated schedules.
config :goodbase, GoodBase.PgFlow, cron_backend: :disabled

# We don't run a server during test. If one is required,
# you can enable the server option below.
config :goodbase_web, GoodBaseWeb.Endpoint,
  http: [ip: {127, 0, 0, 1}, port: 4002],
  secret_key_base: "rgVNZ3l63FSL/d6vMHIcDIZbxE7VvsZyRhdX3KMRHgQ7wkw5icC227U3n4/TA+gf",
  server: false

config :goodbase, GoodBase.Oauth,
  issuer: "http://localhost:4002",
  provision_local_client: true,
  rate_limit_pepper: "test-only-oauth-rate-limit-pepper",
  dcr_ip_limit: 1_000,
  dcr_global_limit: 10_000

config :boruta, Boruta.Oauth, issuer: "http://localhost:4002"

# ArborMCP validates tool arguments in a task it kills after 100ms. The first
# validation in a test run loads the validator's modules while async tests
# compete for the CPU, and can take longer, which fails a valid call with
# "Input validation error: invalid".
config :arbor_mcp, :json_schema, validation_timeout_ms: 5_000

# Print only warnings and errors during test
config :logger, level: :warning

# Capture is off in test. Tests that exercise the writer start it themselves.
config :goodbase, GoodBase.DebugLog, enabled: false

# Rate limiting is off in test so async suites do not share ETS state.
# Tests that verify rate limiting turn it on themselves with async: false.
config :goodbase, GoodBase.RateLimit, enabled: false

# Bypass the shared cache in test so async tests stay isolated. Tests that
# exercise caching start a dynamic cache with `bypass_mode: false`.
config :goodbase, GoodBase.Cache, bypass_mode: true

# Store uploaded files in memory in tests so suites stay fast and isolated.
config :goodbase, GoodBase.Storage, use_memory_backend: true

# Disable the periodic settings reload timer in test: once test_helper.exs puts
# Repo into :manual sandbox mode, a 60s :reload timer hits DBConnection.OwnershipError
# and can take down GoodBase.Supervisor during long umbrella runs.
config :goodbase, GoodBase.Settings.Cache, reload_ms: nil

# Error capture is off in test. Tests that exercise capture start or enable it.
if app_enabled?.(:goodbase_issues) do
  config :goodbase_issues,
    local_enabled: false,
    cloud_enabled: false,
    browser_enabled: false,
    async: false
end

# In test we don't send emails
config :goodbase, GoodBase.Mailer, adapter: Swoosh.Adapters.Test

# Disable swoosh api client as it is only required for production adapters
config :swoosh, :api_client, false

# Initialize plugs at runtime for faster test compilation
config :phoenix, :plug_init_mode, :runtime

# Enable helpful, but potentially expensive runtime checks
config :phoenix_live_view,
  enable_expensive_runtime_checks: true

# Sort query params output of verified routes for robust url comparisons
config :phoenix,
  sort_verified_routes_query_params: true

config :goodbase_web, :cors_origins, ["http://allowed.test"]

if app_enabled?.(:goodbase_webhooks) do
  # Webhooks: allow plain-http receivers on this machine.
  config :goodbase_webhooks, GoodBase.Webhooks, allow_hosts: ["localhost", "127.0.0.1"]

  # Webhooks: a fixed key for signing secrets, for this environment only.
  # Production derives it from GOODBASE_VAULT_KEY.
  config :goodbase, :extra_vault_ciphers,
    webhooks: %{
      "webhooks.signing_secrets" => [
        ciphers: [
          default:
            {GoodBase.Vault.Ciphers.AESGCM,
             key: Base.decode64!("GNsprO6rkMSz4yHUjfpOL3/Is3qD++1ZaGM+JPWs2jU=")}
        ]
      ]
    }
end

if app_enabled?.(:goodbase_search) do
  if System.get_env("SEARCH_VECTOR_TEST") == "1" do
    config :goodbase, GoodBase.Repo, types: GoodBase.Search.VectorTypes
  end

  # goodbase_web tests must run without Search compiled.
  config :goodbase_web, :extra_browser_routers, search: false
  config :goodbase_web, :extra_api_routers, search: false
  config :goodbase_web, :extra_command_palette_providers, search: false
  config :goodbase, :extra_hook_providers, search: false
end

if app_enabled?.(:goodbase_analytics) do
  # Analytics: GoodAnalytics' signing secret, and no partition checks against
  # the sandboxed repo. The other apps' tests run without the analytics hooks;
  # apps/goodbase_analytics/test/test_helper.exs turns them, and identification,
  # on.
  config :good_analytics, api_key_secret: "test-only-good-analytics-secret"
  config :good_analytics, auto_create_partitions: false

  # Connector credentials: a fixed key for this environment only.
  config :goodbase, :extra_vault_ciphers,
    analytics: %{
      "analytics.connector_credentials" => [
        ciphers: [
          default:
            {GoodBase.Vault.Ciphers.AESGCM,
             key: Base.decode64!("B4VS1704EfqyMvgvY39JfUmtgpL8QzZ7SaDU6K/9mfs=")}
        ]
      ]
    }

  config :goodbase_web, :browser_plugs, analytics: false
  config :goodbase_web, :pre_parser_plugs, analytics_beacon: false, analytics_js: false
  config :goodbase_web, :root_head, analytics: false
  config :goodbase_web, :account_on_mount, analytics: false
  config :goodbase_web, :extra_browser_routers, analytics: false
  config :goodbase_web, :admin_nav, analytics: false
  config :goodbase_web, :dashboard_nav, account: [items: [analytics: false]]
  config :goodbase, :extra_permission_features, analytics: false
  # Nor do the other apps' sign-ups and log-ins identify visitors: a test that
  # commits a user outside the sandbox would leave analytics rows behind.
  config :goodbase_analytics, GoodBase.Analytics.Identity, enabled: false
end

if app_enabled?.(:goodbase_payments) do
  config :goodbase_payments, GoodBase.Payments, warm_price_cache: false

  config :goodbase_payments, GoodBase.Payments.Stripe.Client,
    secret_key: "rk_test_goodbase_payments",
    req_options: [plug: {Req.Test, GoodBase.Payments.Stripe}, retry: false]
end
