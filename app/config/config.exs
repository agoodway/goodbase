# This file is responsible for configuring your umbrella
# and **all applications** and their dependencies with the
# help of the Config module.
#
# Note that all applications in your umbrella share the
# same configuration and dependencies, which is why they
# all use the same configuration file. If you want different
# configurations or dependencies per app, it is best to
# move said applications out of the umbrella.
import Config

unless Code.ensure_loaded?(GoodBase.UmbrellaApps) do
  Code.require_file("../umbrella_apps.exs", __DIR__)
end

active_apps = GoodBase.UmbrellaApps.active_apps(Path.expand("..", __DIR__))
app_enabled? = &(&1 in active_apps)

config :goodbase, :scopes,
  user: [
    default: true,
    module: GoodBase.Accounts.Scope,
    assign_key: :current_scope,
    access_path: [:user, :id],
    schema_key: :user_id,
    schema_type: :binary_id,
    schema_table: :users,
    test_data_fixture: GoodBase.AccountsFixtures,
    test_setup_helper: :register_and_log_in_user
  ]

# Configure Mix tasks and generators
config :goodbase,
  namespace: GoodBase,
  ecto_repos: [GoodBase.Repo]

# Authentication policy. Superadmins can override these live at /admin/settings
# (GoodBase.Settings.Sources.Auth); AUTH_* env vars lock them (see runtime.exs).
# User apps register pluggable GoodBase.Auth.LoginMethod modules under `methods: [...]`.
config :goodbase, GoodBase.Auth,
  magic_link_enabled: true,
  password_enabled: true,
  registration_enabled: true,
  require_email_confirmation: true,
  methods: []

# Optional upstream apps register pluggable login methods here so keyword merge
# composes with a user app's `methods: [...]`.
config :goodbase, :extra_auth_methods, []

# Optional upstream apps add options to `mix goodbase.gen.app` here
# (GoodBase.AppGenerator).
config :goodbase, :extra_app_generators, []

# Debug log: selected telemetry events stored for superadmins. Apps choose
# what is captured with GoodBase.DebugLog.register/1; only operational
# settings live here. DEBUG_LOG_ENABLED and DEBUG_LOG_RETENTION_DAYS
# override the first two (see runtime.exs).
config :goodbase, GoodBase.DebugLog,
  enabled: true,
  retention_days: 30,
  capacity: 128,
  max_bytes: 65_536,
  timeout_ms: 2_000

# The Repo's telemetry events start with [:goodbase, :repo], matching the
# app name. (Ecto's default derives [:good_base, :repo] from the module.)
config :goodbase, GoodBase.Repo, telemetry_prefix: [:goodbase, :repo]

# Shared cache (Nebulex). Local generational ETS with PubSub invalidation
# across nodes (Nebulex.Adapters.Coherent).
config :goodbase, GoodBase.Cache,
  telemetry_prefix: [:goodbase, :cache],
  primary: [
    gc_interval: :timer.hours(12),
    max_size: 100_000,
    allocated_memory: 256_000_000,
    gc_memory_check_interval: :timer.seconds(10)
  ],
  stream_opts: [
    pubsub: GoodBase.PubSub,
    partitions: 1,
    hash: &GoodBase.Cache.stream_hash/1
  ]

# Metrics. TELEMETRY_ENABLED overrides the flag (see runtime.exs).
config :goodbase_web, GoodBaseWeb.Telemetry, enabled: true

# Rate limiting (Hammer). Backed by ETS with PubSub sync across nodes;
# superadmins can override `:enabled` and every upstream bucket's limit and
# window at /admin/settings (GoodBase.Settings.Sources.RateLimit). Set
# `buckets: [api: [window_seconds: 60, limit: 300]]` to change defaults,
# `key: false` (or `limit: 0`) to disable a bucket, or
# `backend: MyApp.RateLimit` to use another Hammer backend (such as Redis).
# RATE_LIMIT_ENABLED locks `:enabled` (see runtime.exs).
config :goodbase, GoodBase.RateLimit,
  enabled: true,
  clean_period: 60_000,
  key_older_than: 86_400_000,
  buckets: []

# Configure the mailer
#
# By default it uses the "Local" adapter which stores the emails
# locally. You can see the emails in your browser, at "/dev/mailbox".
#
# MAILER_ADAPTER and its variables pick another adapter, and MAIL_FROM and
# MAIL_FROM_NAME the sender (see config/runtime.exs).
config :goodbase, GoodBase.Mailer,
  adapter: Swoosh.Adapters.Local,
  from_name: "GoodBase",
  from_address: "contact@example.com"

config :goodbase_web,
  namespace: GoodBaseWeb,
  ecto_repos: [GoodBase.Repo],
  generators: [context_app: :goodbase, binary_id: true]

if app_enabled?.(:goodbase_realtime) do
  config :goodbase, :extra_hook_sources, realtime: GoodBase.Realtime
  config :goodbase_realtime, resources: []
end

if app_enabled?.(:goodbase_web) do
  config :goodbase, :extra_hook_sources, command_palette: GoodBaseWeb.CommandPalette
end

# Webhooks (optional app): its own migrations run on GoodBase.Repo.
if app_enabled?.(:goodbase_webhooks) do
  config :goodbase, :extra_plugin_validators,
    inbound_webhooks: GoodBase.Webhooks.Inbound.PluginExtension

  config :goodbase, :plugin_impact_providers, inbound_webhooks: GoodBase.Webhooks.Inbound
  config :goodbase_webhooks, :extra_inbound_handlers, []
  config :goodbase_webhooks, ecto_repos: [GoodBase.Repo]
  config :goodbase, :extra_workloads, goodbase_webhooks: GoodBase.Webhooks.Supervisor
  config :goodbase, :extra_pgflow_consumers, webhooks: :goodbase_webhooks

  config :goodbase, :extra_pgflow_prune,
    webhooks: ~w(webhook_deliver webhook_sweep webhook_retention webhook_inbound_process)

  config :goodbase, :extra_vault_sources, webhooks: GoodBase.Webhooks.VaultNamespaces
end

# CDC (opt-in app): add `[include: [:goodbase_cdc]]` to `app/user_apps.exs`.
# Capture stays disabled until config/user_app.exs sets `enabled: true` and
# admits the plugin (see docs/features/cdc/README.md).
if app_enabled?.(:goodbase_cdc) do
  config :goodbase_cdc, ecto_repos: [GoodBase.Repo]
  config :goodbase_cdc, GoodBase.CDC, enabled: false
end

if app_enabled?.(:goodbase_observability) do
  config :goodbase_observability, GoodBase.Observability, enabled: false
  config :goodbase, GoodBase.Features, counts: GoodBase.Observability.Counts

  config :goodbase, :extra_release_tasks,
    observability: {GoodBase.Observability.Release, :post_migrate}
end

# Payments (opt-in app): add `[include: [:goodbase_payments]]` to `app/user_apps.exs`.
# Configure plans in `config/user_app.exs` and `STRIPE_SECRET_KEY` in the environment
# (see docs/features/payments.md).
if app_enabled?.(:goodbase_payments) do
  config :goodbase_payments, ecto_repos: [GoodBase.Repo]

  config :goodbase_payments, GoodBase.Payments,
    provider: GoodBase.Payments.Stripe.Provider,
    free_plan: nil,
    default_currency: "usd",
    currencies: ["usd"],
    plans: [],
    checkout: [
      automatic_tax: false,
      tax_id_collection: false,
      allow_promotion_codes: true
    ],
    past_due_grace_days: 7

  config :goodbase_payments, GoodBase.Payments.Stripe.Client, api_version: "2026-12-16.endive"

  config :goodbase, :extra_workloads, goodbase_payments: GoodBase.Payments.Application
  config :goodbase, :extra_pgflow_consumers, payments: {:goodbase_payments, :workers}

  config :goodbase, :extra_pgflow_prune,
    payments: ~w(payments_reconcile payments_seat_sync payments_usage_report)

  config :goodbase, :setup_providers, payments: GoodBase.Payments.Setup

  # Local development forwards events through `mix goodbase.payments.stripe.listen`
  # instead of a Stripe Event Destination.
  config :goodbase_payments, GoodBase.Payments.Setup,
    require_event_destination: config_env() != :dev
end

# Issues (optional app): local error tracking under /admin/errors and optional
# GoodIssues Cloud forwarding. Exclude `:goodbase_issues` in `app/user_apps.exs`
# (or delete `apps/goodbase_issues`) if you do not want it.
if app_enabled?.(:goodbase_issues) do
  config :goodbase_issues,
    ecto_repos: [GoodBase.Repo],
    local_enabled: true,
    browser_enabled: true,
    retention_days: 30,
    local_capacity: 128,
    cloud_enabled: true,
    async: true

  config :goodbase, :extra_settings_sources, issues: GoodBase.Issues.SettingsSource
  config :goodbase, :extra_workloads, goodbase_issues: GoodBase.Issues.Workloads
end

# Support (optional app): its own migrations run on GoodBase.Repo.
if app_enabled?.(:goodbase_support) do
  config :goodbase, :extra_hook_sources, support: GoodBase.Support.Lifecycle
  config :goodbase_support, ecto_repos: [GoodBase.Repo]
end

# Web origins allowed to call the API from a browser. None by default; set
# per environment (CORS_ORIGINS in production).
config :goodbase_web, :cors_origins, []

# The product's name and mark in the web app; see `GoodBaseWeb.Brand`. A
# user app sets its own, and can add `logo: "/images/logo.svg"`.
config :goodbase_web, :brand, name: "GoodBase", mark: "GB"

# Admin nav: dropdown groups (`label` + `items`) and direct links (`label` +
# `path`), shown in this order. Keyword config deep-merges, so a user app can
# add an item to an existing group, add a new group or top-level link, or turn
# any entry off with `key: false`.
config :goodbase_web, :admin_nav,
  system: [
    label: "System",
    items:
      [
        debug_log: [label: "Debug log", path: "/admin/debug-log"],
        workflows: [label: "Workflows", path: "/admin/workflows"],
        units: [label: "Units", path: "/admin/units"],
        plugins: [label: "Plugins", path: "/admin/plugins"],
        files: [label: "Files", path: "/admin/files"],
        caches: [label: "Caches", path: "/admin/caches"],
        cluster: [label: "Cluster", path: "/admin/cluster"],
        setup: [label: "Setup", path: "/admin/setup"],
        components: [label: "Components", path: "/admin/components"]
      ] ++
        if(app_enabled?.(:goodbase_runtime),
          do: [runtime: [label: "Runtime access", path: "/admin/runtime"]],
          else: []
        ) ++
        if(app_enabled?.(:goodbase_search) and config_env() != :test,
          do: [search: [label: "Search", path: "/admin/search"]],
          else: []
        )
  ],
  configuration: [
    label: "Configuration",
    items: [
      feature_flags: [label: "Feature flags", path: "/admin/feature-flags"],
      account_profiles: [label: "Account profiles", path: "/admin/account-profiles"],
      data_migrations: [label: "Data migrations", path: "/admin/data-migrations"],
      templates: [label: "Templates", path: "/admin/templates"],
      api_keys: [label: "API keys", path: "/admin/api-keys"],
      settings: [label: "Settings", path: "/admin/settings"]
    ]
  ],
  accounts: [label: "Accounts", path: "/admin/accounts"],
  users: [label: "Users", path: "/admin/users"]

if app_enabled?.(:goodbase_issues) do
  config :goodbase_web, :admin_nav, errors: [label: "Errors", path: "/admin/errors"]
end

# Dashboard sidebar: sections of items, shown in this order. Keyword config
# deep-merges, so a user app adds an item to a section, or a new section,
# without restating the defaults; `key: false` removes an item or a section.
# See `GoodBaseWeb.Layouts.sidebar_content/1`.
config :goodbase_web, :dashboard_nav,
  overview: [
    label: "Overview",
    items: [
      dashboard: [
        label: "Dashboard",
        icon: "hero-squares-2x2",
        path: "/dashboard/accounts/:account_slug"
      ]
    ]
  ],
  account: [
    label: "Account",
    items: [
      account_profile: [
        label: "Profile and usage",
        icon: "hero-chart-bar",
        path: "/dashboard/accounts/:account_slug/profile"
      ],
      account_users: [
        label: "Users",
        icon: "hero-users",
        path: "/dashboard/accounts/:account_slug/users",
        permission: "members:view"
      ],
      account_roles: [
        label: "Roles",
        icon: "hero-shield-check",
        path: "/dashboard/accounts/:account_slug/roles",
        permission: "roles:view"
      ],
      service_accounts: [
        label: "Service accounts",
        icon: "hero-cpu-chip",
        path: "/dashboard/accounts/:account_slug/service-accounts",
        permission: "service_accounts:view",
        hide_while_impersonating: true
      ],
      plugins: [
        label: "Plugins",
        icon: "hero-puzzle-piece",
        path: "/dashboard/accounts/:account_slug/plugins",
        permission: "plugins:view",
        hide_while_impersonating: true
      ],
      plugin_rules: [
        label: "Rules",
        icon: "hero-adjustments-horizontal",
        path: "/dashboard/accounts/:account_slug/plugin-rules",
        permission: "hooks:manage_rules",
        hide_while_impersonating: true
      ],
      account_settings: [
        label: "Settings",
        icon: "hero-cog-6-tooth",
        path: "/dashboard/accounts/:account_slug/settings",
        permission: "account:manage"
      ],
      # Turning MCP off (GoodBase.MCP enabled: false) also needs `mcp: false` here.
      mcp: [
        label: "MCP",
        icon: "hero-cpu-chip",
        path: "/dashboard/accounts/:account_slug/mcp",
        permission: "mcp:connect"
      ]
    ]
  ],
  you: [
    label: "You",
    items: [
      # Settings are refused while impersonating.
      settings: [
        label: "Settings",
        icon: "hero-cog-6-tooth",
        path: "/users/settings",
        hide_while_impersonating: true
      ]
    ]
  ]

# The dashboard's account menu, between Admin and Log out. Items take the
# same options as :dashboard_nav items (use a -mini icon). Keyword config
# merges by key, so a user app adds an item without restating these;
# `key: false` removes one.
config :goodbase_web, :user_menu,
  notification_settings: [
    label: "Notifications",
    icon: "hero-bell-mini",
    path: "/dashboard/accounts/:account_slug/settings/notifications"
  ],
  # Settings are refused while impersonating.
  settings: [
    label: "Settings",
    icon: "hero-cog-6-tooth-mini",
    path: "/users/settings",
    hide_while_impersonating: true
  ]

# Dashboard top bar widgets, left of the notification bell: a keyword list of
# `key: {Module, :function}` function components. None upstream; see
# `GoodBaseWeb.Layouts.top_bar_widgets/1`.
config :goodbase_web, :dashboard_top_bar, []

# Extra browser routers for optional upstream apps (user apps use :browser_router).
config :goodbase_web, :extra_browser_routers, []

config :goodbase_web, :extra_api_routers, []
config :goodbase_web, :extra_api_channels, []
config :goodbase_web, :extra_live_dashboard_pages, []
config :goodbase_web, :package_dashboard_pages, []

# Pre-parser endpoint plugs (key: {PlugModule, opts}); see `GoodBaseWeb.Plugs.EndpointPlugs`.
config :goodbase_web, :pre_parser_plugs, []

# Extra elements rendered in root.html.heex <head> (key: {Module, :function}).
config :goodbase_web, :root_head, []

if config_env() == :dev and app_enabled?.(:goodbase_runtime) do
  config :goodbase_runtime, GoodBase.Runtime.Diagnostics, trusted_apps: [:goodbase, :goodbase_web]
  config :goodbase_web, :root_head, runtime: {GoodBase.Runtime.Observation.Views.Head, :root_head}
end

if app_enabled?.(:goodbase_issues) do
  config :goodbase_web, :extra_browser_routers, issues: GoodBase.IssuesWeb.Router

  config :goodbase_web, :pre_parser_plugs,
    issues_static: {GoodBase.IssuesWeb.Plugs.Static, []},
    issues_browser_errors: {GoodBase.IssuesWeb.Plugs.BrowserErrorForward, []}

  config :goodbase_web, :root_head,
    issues_browser_reporter: {GoodBase.IssuesWeb.Components, :browser_reporter_meta}
end

# Plugs appended to the `:browser` pipeline, after `:fetch_current_scope_for_user`:
# a keyword list of `key: Module` or `key: {Module, opts}`. See `GoodBaseWeb.Plugs.BrowserPlugs`.
config :goodbase_web, :browser_plugs, []

# Components rendered right before `</body>` in `root.html.heex`: a keyword list
# of `key: {Module, :function}`. See `GoodBaseWeb.Layouts.root_body/1`.
config :goodbase_web, :root_body, []

# on_mount hooks for every account page: `key: Module` or `key: {Module, arg}`.
# See `GoodBaseWeb.AccountOnMount`.
config :goodbase_web, :account_on_mount, []

# on_mount hooks for every /admin page, in the same shape. `setup_banner`
# counts pending setup steps for the banner in `GoodBaseWeb.Layouts.admin/1`.
config :goodbase_web, :admin_on_mount, setup_banner: {GoodBaseWeb.Admin.SetupLive, :banner}

# Analytics (apps/goodbase_analytics, optional): GoodAnalytics on GoodBase.Repo,
# with its tables in the good_analytics schema. The hooks below add the
# tracking plug, the browser client and its endpoint to every page. See
# docs/features/analytics.md; config/runtime.exs sets api_key_secret.
# :account_on_mount records each account page view in the account's workspace.
if app_enabled?.(:goodbase_analytics) do
  config :goodbase_analytics, ecto_repos: [GoodBase.Repo]
  config :good_analytics, repo: GoodBase.Repo
  config :goodbase, :extra_workloads, goodbase_analytics: GoodBase.Analytics.Application
  config :goodbase, :extra_pgflow_consumers, analytics: :goodbase_analytics
  # Connector credentials go through the core vault, not a Cloak vault.
  config :goodbase, :extra_vault_sources, analytics: GoodBase.Analytics.CredentialVault
  config :good_analytics, :cloak_vault, GoodBase.Analytics.CredentialVault
  config :ua_inspector, remote_release: "6.5.2"

  config :goodbase_web, :browser_plugs,
    analytics: {GoodAnalytics.Core.Tracking.Plug, referrer_policy: false}

  config :goodbase_web, :pre_parser_plugs,
    analytics_beacon: {GoodBase.AnalyticsWeb.Beacon, []},
    analytics_js:
      {Plug.Static,
       [
         at: "/ga/js",
         from: {:good_analytics, "priv/static/js"},
         only: ~w(good-analytics.js thumbmark.js vendor)
       ]}

  config :goodbase_web, :root_head, analytics: {GoodBase.AnalyticsWeb.Head, :script}
  config :goodbase_web, :account_on_mount, analytics: GoodBase.AnalyticsWeb.AccountTracking
  # The report pages: /admin/analytics for the app workspace, and each
  # account's at /dashboard/accounts/:slug/analytics for holders of
  # analytics:view.
  config :goodbase_web, :extra_browser_routers, analytics: GoodBase.AnalyticsWeb.Router
  config :goodbase_web, :admin_nav, analytics: [label: "Analytics", path: "/admin/analytics"]
  config :goodbase, :extra_permission_features, analytics: GoodBase.Analytics.Permissions

  config :goodbase_web, :dashboard_nav,
    account: [
      items: [
        analytics: [
          label: "Analytics",
          icon: "hero-chart-bar",
          path: "/dashboard/accounts/:account_slug/analytics",
          permission: "analytics:view"
        ]
      ]
    ]
end

config :goodbase, :extra_workloads, goodbase_web: GoodBaseWeb.Application

config :goodbase, :extra_feature_sources,
  goodbase_web: [
    GoodBaseWeb.Features.Members,
    GoodBaseWeb.Features.Account,
    GoodBaseWeb.Features.Notifications
  ]

# Catalog mistakes raise in development and test. Production logs and skips them.
config :goodbase, GoodBase.Features, strict: config_env() != :prod

# Configures the endpoint
config :goodbase_web, GoodBaseWeb.Endpoint,
  url: [host: "localhost"],
  adapter: Bandit.PhoenixAdapter,
  render_errors: [
    formats: [html: GoodBaseWeb.ErrorHTML, json: GoodBaseWeb.ErrorJSON],
    layout: false
  ],
  pubsub_server: GoodBase.PubSub,
  live_view: [signing_salt: "GPe4BsZ9"]

# Configure esbuild (the version is required)
config :esbuild,
  version: "0.25.4",
  goodbase_web: [
    args:
      ~w(js/app.js --bundle --target=es2022 --outdir=../priv/static/assets/js --external:/fonts/* --external:/images/* --alias:@=.),
    cd: Path.expand("../apps/goodbase_web/assets", __DIR__),
    env: %{"NODE_PATH" => [Path.expand("../deps", __DIR__), Mix.Project.build_path()]}
  ]

# Configure tailwind (the version is required)
config :tailwind,
  version: "4.3.3",
  goodbase_web: [
    args: ~w(
      --input=assets/css/app.css
      --output=priv/static/assets/css/app.css
    ),
    cd: Path.expand("../apps/goodbase_web", __DIR__),
    env: %{"NODE_PATH" => [Path.expand("../deps", __DIR__), Mix.Project.build_path()]}
  ]

# Configure Elixir's Logger
config :logger, :default_formatter,
  format: "$time $metadata[$level] $message\n",
  metadata: [:request_id]

# Use Jason for JSON parsing in Phoenix
config :phoenix, :json_library, Jason

# Request params kept out of logs and error reports. A key is filtered when it
# contains one of these strings, so "token" covers access_token and
# refresh_token, "code" covers code_verifier, "secret" covers client_secret,
# "auth_value" covers a webhook endpoint's auth header value, "setting_values"
# covers the settings sent to PATCH /api/v1/admin/settings and from the
# /admin/settings page, and "arguments" covers what callers pass to MCP tools
# and prompts, such as a secret setting.
config :phoenix, :filter_parameters, [
  "password",
  "secret",
  "token",
  "code",
  "auth_value",
  "setting_values",
  "arguments"
]

# Repo PgFlow enqueues through when its supervisor is not running (tests).
config :pgflow, repo: GoodBase.Repo

# Additional permission features, one module per feature. A user app lists
# its own feature modules here; the upstream features (Members, Roles) are
# always present and must not be listed.
config :goodbase, GoodBase.Authorization, features: []
# Optional upstream apps add theirs under their own key here instead, so a
# user app's `features:` list never replaces them. See
# GoodBase.Authorization.Catalog.
config :goodbase, :extra_permission_features, spending: GoodBase.Spending.Permissions

config :goodbase, :extra_notification_sources,
  data_migrations: GoodBase.DataMigration.Notifications,
  account_profiles: GoodBase.Notifications.Sources.AccountProfiles

config :goodbase, :extra_profile_operations,
  api: GoodBaseWeb.AccountProfiles.ApiOperations,
  mcp: GoodBase.AccountProfiles.MCPOperations

# A full time zone database, so digest schedules can be kept in local time.
config :elixir, :time_zone_database, Tz.TimeZoneDatabase

# Notifications. A user app lists its own GoodBase.Notifications.Source
# modules in `sources`; the upstream sources are always present and must not
# be listed. `links` builds the URLs in notification emails.
config :goodbase, GoodBase.Notifications,
  sources: [],
  retention_days: 90,
  links: GoodBaseWeb.NotificationLinks

# Saved views. A user app lists its own GoodBase.Views.Page modules in
# `pages`; the upstream Members page is always present and must not be listed.
config :goodbase, GoodBase.Views, pages: []

# Managed cloud/local file storage (GoodBase.Storage, built on Waffle + ExAws + Req).
# A user app lists its own GoodBase.Storage.Uploader modules in `uploaders`;
# the upstream General uploader is always present. Non-secret operational
# settings live in GoodBase.Settings.Sources.Storage (/admin/settings).
config :ex_aws,
  http_client: ExAws.Request.Req,
  json_codec: Jason

config :waffle,
  storage: GoodBase.Storage.Adapter,
  http_client: Waffle.HTTPClient.Req

config :goodbase, GoodBase.Storage,
  uploaders: [],
  links: GoodBaseWeb.StorageLinks

# To serve only the storage MCP tools, or add GoodBase.Storage.MCP.FileTools to
# your own GoodBase.MCP.Server components:
# config :goodbase, GoodBase.MCP, server: GoodBase.Storage.MCP.Server

config :goodbase, GoodBase.Oauth,
  enabled: true,
  issuer: "http://localhost:4000",
  redirect_uri: "http://127.0.0.1/callback",
  client_id: "11111111-1111-4111-8111-111111111111",
  spa_client_id: "22222222-2222-4222-8222-222222222222",
  spa_redirect_uri: "http://localhost:3000/auth/callback",
  spa_clients: [],
  native_clients: [],
  provision_local_client: false,
  # Token lifetimes. The service lifetime is for service accounts, the others for
  # every other client. GoodBase.Oauth.Lifetimes says when a change applies.
  access_token_ttl_seconds: 3_600,
  refresh_token_ttl_seconds: 2_592_000,
  service_token_ttl_seconds: 900,
  # When true, dynamic registration accepts any public https:// redirect URI.
  # Also the `oauth:dcr_allow_any_https` app setting (OAUTH_DCR_ALLOW_ANY_HTTPS).
  dcr_allow_any_https: false,
  dcr_body_limit: 16_384,
  dcr_max_client_name_length: 128,
  dcr_max_redirects: 8,
  dcr_max_redirect_uri_length: 512,
  dcr_ip_limit: 10,
  dcr_global_limit: 100,
  dcr_window_seconds: 3_600,
  dcr_unused_ttl_seconds: 1_209_600,
  cimd_body_limit: 16_384,
  cimd_timeout_ms: 3_000,
  cimd_cache_ttl_seconds: 60,
  dcr_redirect_allowlist: [
    "https://claude.ai/api/mcp/auth_callback",
    "https://claude.com/api/mcp/auth_callback",
    "https://vscode.dev/redirect",
    "https://insiders.vscode.dev/redirect",
    "https://antigravity.google/oauth-callback",
    "https://grok.com/connectors-oauth-exchange-code/",
    "https://console.x.ai/connectors-oauth-exchange-code/",
    "cursor://anysphere.cursor-mcp/oauth/callback",
    "https://cursor.com/agents/mcp/oauth/callback",
    "https://cursor.com/bot/mcp/oauth/callback",
    "https://www.cursor.com/agents/mcp/oauth/callback",
    "https://ampcode.com/auth/mcp/callback"
  ],
  # A user app appends its own redirect URIs here; the list above stays upstream's.
  extra_dcr_redirects: [],
  # A deployment's own, from OAUTH_EXTRA_DCR_REDIRECTS (runtime.exs).
  runtime_dcr_redirects: []

if config_env() in [:dev, :test] do
  config :goodbase, GoodBase.Oauth,
    dev_native_client: %{
      id: "44444444-4444-4444-8444-444444444444",
      name: "GoodBase iOS (dev)",
      redirect_uris: ["org.goodbase.starter:/oauth/callback"]
    }
end

# Forwarded headers are honoured only from these peers; the OAuth
# client-registration rate limit keys on this IP. Narrow both lists to the
# proxy actually in front of the app (for example only "x-forwarded-for", or
# only "fly-client-ip" on Fly): a proxy that passes a client-supplied copy of a
# listed header lets a caller choose their IP.
config :goodbase_web, GoodBaseWeb.ClientIP,
  headers: ["fly-client-ip", "cf-connecting-ip", "x-real-ip", "x-forwarded-for"],
  trusted_proxies: [
    "127.0.0.0/8",
    "10.0.0.0/8",
    "172.16.0.0/12",
    "192.168.0.0/16",
    "::1/128",
    "fc00::/7"
  ]

config :goodbase, GoodBase.MCP, enabled: true, allowed_hosts: :any, allowed_origins: []

# Distributed processes via Horde (GoodBase.Horde). A user app starts
# cluster-wide processes through GoodBase.Horde and can lock down which
# modules may run (`allowed_modules: [...]`) and which BEAM nodes may join
# (`trusted_suffixes: [...]`, or CLUSTER_TRUSTED_SUFFIXES at runtime) in
# config/user_app.exs.
config :goodbase, GoodBase.Horde,
  enabled: true,
  allowed_modules: [],
  trusted_suffixes: []

# GenServer state checkpointing via Durex (GoodBase.Durex). Uses PostgreSQL on
# GoodBase.Repo by default (`Durex.Store.Postgres`, table `durex.checkpoints`).
# A user app can set its own `:app_name`, switch `:store` (for example to
# `Durex.Store.Redis`, `Durex.Store.Tigris`, or a custom `Durex.Store`), or
# disable checkpointing (`enabled: false`) in config/user_app.exs.
config :durex, :app_name, :goodbase

config :durex, Durex.Store.Postgres,
  repo: GoodBase.Repo,
  prefix: "durex"

config :goodbase, GoodBase.Durex,
  enabled: true,
  store: Durex.Store.Postgres

# Webhooks (apps/goodbase_webhooks): to turn it on, put these lines in
# config/user_app.exs with your own sources, mount the routes in your routers,
# and set GOODBASE_VAULT_KEY in production. See
# docs/features/webhooks.md.
# config :goodbase, :extra_permission_features, webhooks: GoodBase.Webhooks.Permissions
# config :goodbase, :extra_notification_sources, webhooks: GoodBase.Webhooks.NotificationSource
# config :goodbase_webhooks, GoodBase.Webhooks, sources: [MyApp.Webhooks.Orders]
#
# config :goodbase_web, :dashboard_nav,
#   account: [
#     items: [
#       webhooks: [
#         label: "Webhooks",
#         icon: "hero-bolt",
#         path: "/dashboard/accounts/:account_slug/webhooks",
#         permission: "webhooks:view"
#       ]
#     ]
#   ]
#
# To serve its MCP tools alongside your own server or components:
# config :goodbase, :extra_mcp_components,
#   webhooks: [GoodBase.Webhooks.MCP.EndpointTools, GoodBase.Webhooks.MCP.DeliveryTools]
#
# Inbound webhooks (apps/goodbase_webhooks): works independently of outbound
# webhooks. Put these lines in config/user_app.exs with your handler modules,
# mount inbound_webhook_admin_routes() in admin_scope and
# inbound_webhook_api_routes() in your ApiRouter, and set GOODBASE_VAULT_KEY
# in production:
# config :goodbase_webhooks, GoodBase.Webhooks.Inbound, handlers: [MyApp.Webhooks.Resend]
# config :goodbase_web, :webhook_receiver_plug, GoodBaseWeb.Webhooks.Inbound.Plug
# config :goodbase_web, :admin_nav,
#   system: [
#     items: [
#       inbound_webhooks: [label: "Inbound webhooks", path: "/admin/inbound-webhooks"]
#     ]
#   ]
#
# To also let accounts manage their own inbound endpoints at
# `/dashboard/accounts/:account_slug/webhooks/inbound` and
# `/api/v1/inbound-webhooks`, opt handlers in with `scope: :account` or
# `scope: :both`, add `GoodBase.Webhooks.Inbound.Permissions` to
# `:extra_permission_features`, mount `account_inbound_webhook_routes()`
# in `account_scope` (before `webhook_routes()` when both are mounted) and
# `account_inbound_webhook_api_routes()` in your `ApiRouter`, and add the
# sidebar item:
# config :goodbase_web, :dashboard_nav,
#   account: [
#     items: [
#       inbound_webhooks: [
#         label: "Inbound webhooks",
#         icon: "hero-arrow-down-tray",
#         path: "/dashboard/accounts/:account_slug/webhooks/inbound",
#         permission: "inbound_webhooks:view"
#       ]
#     ]
#   ]

# Support (apps/goodbase_support): opt-in chat widget, customer ticket portal,
# /admin/support console, and optional AI responder. Exclude `:goodbase_support`
# in `app/user_apps.exs` (or delete `apps/goodbase_support`) if you do not need
# support. In `:test`, upstream suites stay isolated and `goodbase_support`'s
# own test helpers enable its registries and web hooks. Keyword-merged
# `:extra_*` keys never clobber your own `features:` or `sources:`. See
# docs/features/support.md.
if app_enabled?.(:goodbase_support) and config_env() != :test do
  config :goodbase, :extra_permission_features, support: GoodBase.Support.Permissions
  config :goodbase, :extra_notification_sources, support: GoodBase.Support.Notifications
  config :goodbase, :extra_email_template_sources, support: GoodBase.Support.EmailTemplates
  config :goodbase, :extra_feature_flag_sources, support: GoodBase.Support.FeatureFlagSource

  config :goodbase, :extra_storage_uploaders,
    support_screenshots: GoodBase.Support.Storage.Screenshots,
    support_attachments: GoodBase.Support.Storage.Attachments

  config :goodbase_web, :extra_browser_routers, support: GoodBase.SupportWeb.Router
  config :goodbase_web, :browser_plugs, support_visitor: GoodBase.SupportWeb.VisitorCookiePlug
  config :goodbase_web, :root_body, support_widget: {GoodBase.SupportWeb.Widget, :launcher}

  config :goodbase_web, :dashboard_nav,
    account: [
      items: [
        support: [
          label: "Support",
          icon: "hero-lifebuoy",
          path: "/dashboard/accounts/:account_slug/support",
          permission: "support:view"
        ]
      ]
    ]

  config :goodbase_web, :admin_nav, support: [label: "Support", path: "/admin/support"]
end

if app_enabled?.(:goodbase_payments) and config_env() != :test do
  config :goodbase, :extra_permission_features, payments: GoodBase.Payments.Permissions
  config :goodbase, :extra_notification_sources, payments: GoodBase.Payments.Notifications
  config :goodbase, :extra_email_template_sources, payments: GoodBase.Payments.EmailTemplates
  config :goodbase, :extra_hook_providers, payments: GoodBase.Payments.Lifecycle
  config :goodbase, GoodBase.Hooks, delivery: {GoodBase.Hooks.DeliveryAdapter, []}

  config :goodbase, :extra_pgflow_jobs,
    payments: [
      GoodBase.Payments.ReconcileJob,
      GoodBase.Payments.SeatSyncJob,
      GoodBase.Payments.UsageReportJob
    ]

  if app_enabled?.(:goodbase_webhooks) do
    config :goodbase_webhooks, :extra_inbound_handlers,
      stripe: GoodBase.Payments.Stripe.WebhookHandler
  end

  config :goodbase_web, :extra_browser_routers, payments: GoodBase.PaymentsWeb.Router

  config :goodbase_web, :dashboard_top_bar,
    payments: {GoodBase.PaymentsWeb.TopBar, :billing_banner}

  config :goodbase_web, :admin_account_sections,
    billing: [label: "Billing", component: GoodBase.PaymentsWeb.Admin.AccountBillingComponent]

  config :goodbase_web, :user_menu,
    billing: [
      label: "Billing",
      icon: "hero-credit-card-mini",
      path: "/dashboard/accounts/:account_slug/billing",
      permission: "billing:view"
    ]
end

# Optional AI responder: stays off until SUPPORT_BOT_ENABLED=true (and
# XAI_API_KEY is set) or bot_enabled: true is configured.
if app_enabled?.(:goodbase_support) do
  config :goodbase, :extra_workloads, goodbase_support: GoodBase.Support.Application
  config :goodbase, :extra_pgflow_consumers, support: {:goodbase_support, :reminders}

  config :goodbase, :extra_pgflow_prune,
    support: ~w(support_reminder_sweep support_reminder_deliver)

  config :goodbase_support,
    bot_enabled: false,
    allow_anonymous_bot: true,
    max_anonymous_bot_turns: 10,
    on_responder_error: :handoff,
    unanswered_reminder_minutes: 10,
    responder: [
      module: GoodBase.Support.Responders.Grok,
      model: "grok-4-fast-reasoning",
      system_prompt: "You are a helpful product support assistant."
    ]
end

if app_enabled?.(:goodbase_search) do
  config :goodbase, :extra_permission_features, search: GoodBase.Search.PaidPermissions
  config :goodbase_search, ecto_repos: [GoodBase.Repo]
  config :goodbase, :extra_workloads, goodbase_search: GoodBase.Search.Application

  config :goodbase, :extra_pgflow_consumers,
    search_drain: {:goodbase_search, :drain},
    search_vectors: {:goodbase_search, :vectors}

  config :goodbase_web, :extra_browser_routers, search: GoodBase.SearchWeb.Router
  config :goodbase_web, :extra_api_routers, search: GoodBase.SearchWeb.ApiRouter
  config :goodbase, :extra_hook_providers, search: GoodBase.SearchWeb.Palette
  config :goodbase_web, :extra_command_palette_providers, search: {:hook, "search.palette"}
end

config :boruta, Boruta.Oauth,
  repo: GoodBase.Repo,
  issuer: "http://localhost:4000",
  contexts: [resource_owners: GoodBase.Oauth.ResourceOwners]

# Webhooks: default to the example modules in dev and test before
# config/user_app.exs loads, so a user app's own config replaces them.
if config_env() in [:dev, :test] do
  if app_enabled?.(:goodbase_webhooks) do
    config :goodbase_webhooks, GoodBase.Webhooks, sources: [GoodBase.Webhooks.Example]

    config :goodbase_webhooks, GoodBase.Webhooks.Inbound,
      handlers: [GoodBase.Webhooks.Inbound.Example]
  end
end

config :goodbase, GoodBase.Plugins,
  registration_validators: [
    data_migration: GoodBase.DataMigration.PluginSource,
    api_router: GoodBaseWeb.ApiRouter,
    channel: GoodBaseWeb.AppChannel,
    pre_parser_plug: GoodBaseWeb.PluginEndpoint,
    browser_plug: GoodBaseWeb.PluginEndpoint,
    account_on_mount: GoodBaseWeb.PluginEndpoint,
    socket: GoodBaseWeb.PluginEndpoint,
    root_head: GoodBaseWeb.PluginEndpoint,
    root_body: GoodBaseWeb.PluginEndpoint,
    browser_router: GoodBaseWeb.PluginMount,
    public_router: GoodBaseWeb.PluginMount,
    admin_router: GoodBaseWeb.PluginMount,
    admin_navigation: GoodBaseWeb.PluginMount,
    user_menu: GoodBaseWeb.PluginMount,
    navigation: GoodBaseWeb.PluginMount,
    post_session_plug: GoodBaseWeb.PluginMount,
    assets: GoodBaseWeb.PluginAssets,
    permission_feature: GoodBase.DomainExtensions,
    mcp_component: GoodBase.DomainExtensions,
    notification_source: GoodBase.DomainExtensions,
    settings_source: GoodBase.DomainExtensions,
    email_template_source: GoodBase.DomainExtensions,
    feature_flag_source: GoodBase.DomainExtensions,
    storage_uploader: GoodBase.DomainExtensions,
    hook_source: GoodBase.DomainExtensions,
    hook_provider: GoodBase.DomainExtensions,
    rule_provider: GoodBase.DomainExtensions,
    command_palette_provider: GoodBaseWeb.PluginProviders,
    settings: GoodBase.Plugins.Configuration,
    secret_slots: GoodBase.Plugins.Configuration,
    services: GoodBase.Plugins.Configuration,
    runtime: GoodBase.Plugins.Runtime,
    workload: GoodBase.PgFlow,
    workload_source: GoodBase.Workloads.Source,
    feature_source: GoodBase.DomainExtensions,
    pgflow_group: GoodBase.PgFlow.PluginGroup,
    vault_namespace: GoodBase.Vault.Registry
  ]

config :goodbase, :extra_workloads, goodbase: GoodBase.PgFlow
config :goodbase, :extra_pgflow_jobs, []
config :goodbase, :extra_pgflow_flows, []

# Queues whose finished runs GoodBase.PgFlow.PruneJob deletes after seven days.
config :goodbase, :extra_pgflow_prune, goodbase: ~w(
    notification_deliver notification_sweep notification_retention notification_push
    notification_digest_dispatch notification_digest_send audit_deliver hooks_deliver
    storage_cleanup_pending storage_purge_deleted durex_prune_expired
    spending_sweep spending_reconcile spending_alerts
    account_profile_alerts data_migration pgflow_prune setup_recheck
  )

config :goodbase, :extra_release_tasks, []

config :goodbase, :extra_data_migrations,
  plugin_sync: {"goodbase.plugin_sync", GoodBase.DataMigration.Consumers.PluginSync},
  spending_categories: {"goodbase.spending", GoodBase.DataMigration.Consumers.SpendingCategories}

config :goodbase, :extra_seeds, []

# Optional upstream apps declare vault namespaces here (GoodBase.Vault.Registry)
# so keyword merge composes with a user app's `GoodBase.Vault, sources: [...]`.
config :goodbase, :extra_vault_sources, []

config :goodbase_web, :extra_live_reload_patterns, []

config :goodbase, :active_apps, active_apps
config :goodbase, :upstream_apps, GoodBase.UmbrellaApps.upstream_apps()
config :goodbase, :upstream_apps, GoodBase.UmbrellaApps.upstream_apps()

if app_enabled?.(:goodbase_runtime) do
  config :goodbase_runtime,
    local_enabled: false,
    history_enabled: false,
    ecto_repos: [GoodBase.Repo]

  if app_enabled?.(:goodbase_issues) do
    config :goodbase_issues,
           :trusted_failure_provider,
           GoodBase.Runtime.Production.Collector.Callback

    config :goodbase_runtime, :extra_runtime_incident_sinks, local: GoodBase.Issues.IncidentSink
  end

  config :goodbase_web, :extra_api_routers, runtime: GoodBase.RuntimeWeb.ApiRouter
  config :goodbase_web, :extra_browser_routers, runtime: GoodBase.RuntimeWeb.Router
  config :goodbase_web, :unit_examples, GoodBase.RuntimeWeb.UnitExamples

  config :goodbase_web, :pre_parser_plugs, runtime: {GoodBase.RuntimeWeb.Ingress, []}
end

user_app_config = Path.expand("user_app.exs", __DIR__)

if File.exists?(user_app_config) do
  import_config user_app_config
end

# Import environment specific config. This must remain at the bottom
# of this file so it overrides the configuration defined above.
import_config "#{config_env()}.exs"

user_app_env_config = Path.expand("user_app.#{config_env()}.exs", __DIR__)

if File.exists?(user_app_env_config) do
  import_config user_app_env_config
end

# Configure LiveView
config :phoenix_live_view,
  # the attribute set on all root tags. Used for Phoenix.LiveView.ColocatedCSS.
  root_tag_attribute: "phx-r"
