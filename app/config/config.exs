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

# Routines (optional app): its own migrations run on GoodBase.Repo.
if app_enabled?.(:goodbase_routines) do
  config :goodbase_routines, ecto_repos: [GoodBase.Repo]
end

# Webhooks (optional app): its own migrations run on GoodBase.Repo.
if app_enabled?.(:goodbase_webhooks) do
  config :goodbase_webhooks, ecto_repos: [GoodBase.Repo]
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
end

# Support (optional app): its own migrations run on GoodBase.Repo.
if app_enabled?.(:goodbase_support) do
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
    items: [
      debug_log: [label: "Debug log", path: "/admin/debug-log"],
      workflows: [label: "Workflows", path: "/admin/workflows"],
      files: [label: "Files", path: "/admin/files"],
      components: [label: "Components", path: "/admin/components"]
    ]
  ],
  configuration: [
    label: "Configuration",
    items: [
      feature_flags: [label: "Feature flags", path: "/admin/feature-flags"],
      email_templates: [label: "Email templates", path: "/admin/email-templates"],
      settings: [label: "Settings", path: "/admin/settings"]
    ]
  ],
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
      api_keys: [
        label: "API keys",
        icon: "hero-key",
        path: "/dashboard/accounts/:account_slug/api-keys",
        permission: "api_keys:use"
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

# Pre-parser endpoint plugs (key: {PlugModule, opts}); see `GoodBaseWeb.Plugs.EndpointPlugs`.
config :goodbase_web, :pre_parser_plugs, []

# Extra elements rendered in root.html.heex <head> (key: {Module, :function}).
config :goodbase_web, :root_head, []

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

# Analytics (apps/goodbase_analytics, optional): GoodAnalytics on GoodBase.Repo,
# with its tables in the good_analytics schema. The hooks below add the
# tracking plug, the browser client and its endpoint to every page. See the
# README's "Analytics" section; config/runtime.exs sets api_key_secret.
# :account_on_mount records each account page view in the account's workspace.
if app_enabled?.(:goodbase_analytics) do
  config :goodbase_analytics, ecto_repos: [GoodBase.Repo]
  config :good_analytics, repo: GoodBase.Repo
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
# refresh_token, "code" covers code_verifier, and "secret" covers client_secret.
config :phoenix, :filter_parameters, ["password", "secret", "token", "code"]

# Repo PgFlow enqueues through when its supervisor is not running (tests).
config :pgflow, repo: GoodBase.Repo

# Additional permission features, one module per feature. A user app lists
# its own feature modules here; the upstream features (Members, Roles) are
# always present and must not be listed.
config :goodbase, GoodBase.Authorization, features: []
# Optional upstream apps add theirs under their own key here instead, so a
# user app's `features:` list never replaces them. See
# GoodBase.Authorization.Catalog.
config :goodbase, :extra_permission_features, []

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
  issuer: "http://localhost:4000",
  redirect_uri: "http://127.0.0.1/callback",
  client_id: "11111111-1111-4111-8111-111111111111",
  provision_local_client: false,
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
    "https://chatgpt.com/connector_platform_oauth_redirect",
    "https://chatgpt.com/oauth/callback",
    "https://chat.openai.com/oauth/callback",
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

# Routines (apps/goodbase_routines): to serve its tools, put both lines in
# config/user_app.exs. The keyword-merged `:extra_*` keys compose cleanly with
# your own features and MCP server. See the README's "Routines" section.
# config :goodbase, :extra_permission_features, routines: GoodBase.Routines.Permissions
# config :goodbase, :extra_mcp_components,
#   routines: [
#     GoodBase.Routines.MCP.FlowTools,
#     GoodBase.Routines.MCP.ActionTools,
#     GoodBase.Routines.MCP.AgentTools
#   ]

# Webhooks (apps/goodbase_webhooks): to turn it on, put these lines in
# config/user_app.exs with your own sources, mount the routes in your routers,
# and set WEBHOOKS_CLOAK_KEY in production. See the README's "Webhooks"
# section.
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
# inbound_webhook_api_routes() in your ApiRouter, and set WEBHOOKS_CLOAK_KEY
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
# `:extra_*` keys never clobber your own `features:` or `sources:`. See the
# README's "Support" section.
if app_enabled?.(:goodbase_support) and config_env() != :test do
  config :goodbase, :extra_permission_features, support: GoodBase.Support.Permissions
  config :goodbase, :extra_notification_sources, support: GoodBase.Support.Notifications
  config :goodbase, :extra_email_template_sources, support: GoodBase.Support.EmailTemplates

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

# Optional AI responder: stays off until SUPPORT_BOT_ENABLED=true (and
# XAI_API_KEY is set) or bot_enabled: true is configured.
if app_enabled?.(:goodbase_support) do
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

# PgRest (apps/goodbase_pgrest, optional, default off): PostgREST v14-compatible
# REST API over Ecto schemas. To turn it on, put these lines in
# config/user_app.exs and declare resources with `use GoodBase.PgRest.Resource`.
# Exclude `:goodbase_pgrest` in `app/user_apps.exs` (or delete
# `apps/goodbase_pgrest`) if you do not need it. See the README's "PgRest"
# section.
# config :goodbase_pgrest,
#   enabled: true,
#   otp_app: :my_app
#
# config :goodbase_web, :pre_parser_plugs,
#   pgrest: {GoodBase.PgRestWeb.Plug, []}
if app_enabled?.(:goodbase_pgrest) do
  config :goodbase_pgrest, enabled: false
end

config :boruta, Boruta.Oauth,
  repo: GoodBase.Repo,
  issuer: "http://localhost:4000",
  contexts: [resource_owners: GoodBase.Oauth.ResourceOwners]

# Routines and Webhooks: default to the example modules in dev and test before
# config/user_app.exs loads, so a user app's own config replaces them.
if config_env() in [:dev, :test] do
  if app_enabled?.(:goodbase_routines) do
    config :goodbase_routines, GoodBase.Routines.Registry,
      apps: [:goodbase_routines],
      namespaces: [GoodBase.Routines.Example]
  end

  if app_enabled?.(:goodbase_webhooks) do
    config :goodbase_webhooks, GoodBase.Webhooks, sources: [GoodBase.Webhooks.Example]

    config :goodbase_webhooks, GoodBase.Webhooks.Inbound,
      handlers: [GoodBase.Webhooks.Inbound.Example]
  end
end

# A user app's config goes in config/user_app.exs, which upstream never ships,
# so rebasing on upstream does not conflict over it. It loads after the
# defaults above, so its settings win, and before the environment files, so
# dev.exs and test.exs still win for the settings they make.
user_app_config = Path.expand("user_app.exs", __DIR__)

if File.exists?(user_app_config) do
  import_config user_app_config
end

# Import environment specific config. This must remain at the bottom
# of this file so it overrides the configuration defined above.
import_config "#{config_env()}.exs"

# Configure LiveView
config :phoenix_live_view,
  # the attribute set on all root tags. Used for Phoenix.LiveView.ColocatedCSS.
  root_tag_attribute: "phx-r"
