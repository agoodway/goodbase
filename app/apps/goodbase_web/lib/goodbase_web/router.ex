defmodule GoodBaseWeb.Router do
  @moduledoc """
  Routes for the upstream web app.
  """
  use GoodBaseWeb, :router

  import GoodBaseWeb.UserAuth
  import GoodBaseWeb.BrowserRouter, only: [account_scope: 2, admin_scope: 2]

  # `:browser`, `:load_account` and `:without_root_menu`, shared with a user
  # app's browser router.
  GoodBaseWeb.BrowserRouter.pipelines()

  # The API. `:api` is open (the spec and its viewer); `:api_authenticated`
  # needs an API key. Each controller declares what an action needs with
  # `GoodBaseWeb.ApiAccess`.
  pipeline :api do
    plug :accepts, ["json"]
    plug GoodBaseWeb.ApiCors, :cors
    plug OpenApiSpex.Plug.PutApiSpec, module: GoodBaseWeb.ApiSpec
    plug GoodBaseWeb.Plugs.ConfiguredPlugs, :api_plugs
  end

  # `:api_authenticated`, shared with a user app's API router.
  require GoodBaseWeb.ApiRouter
  GoodBaseWeb.ApiRouter.pipelines()

  # The unsubscribe link in notification emails. :browser without the CSRF
  # check: a mail client's one-click POST carries no CSRF token, and the
  # signed token in the path is what authorizes it. protect_from_forgery still
  # saves the page's token in the session. Without it, LiveView refuses the
  # layout's support widget and reloads the page over and over.
  pipeline :notification_unsubscribe do
    plug :accepts, ["html"]
    plug :fetch_session
    plug :fetch_live_flash
    plug :put_root_layout, html: {GoodBaseWeb.Layouts, :root}
    plug :skip_csrf_check
    plug :protect_from_forgery
    plug :put_secure_browser_headers
    plug :fetch_current_scope_for_user
  end

  defp skip_csrf_check(conn, _opts), do: put_private(conn, :plug_skip_csrf_protection, true)

  # Public OAuth endpoints called by MCP clients, some from a browser.
  pipeline :oauth_public do
    plug GoodBaseWeb.Plugs.OauthBasicCredentials
    plug GoodBaseWeb.Plugs.OauthCors
  end

  # Not :api: that one adds the API's own CORS policy and OpenAPI spec.
  pipeline :oauth_json do
    plug :accepts, ["json"]
  end

  # MCP over Streamable HTTP, one endpoint per account. Not :browser (no
  # cookies or CSRF) and not :api (the same POST may answer JSON or SSE, and
  # :api adds the API's own CORS policy).
  pipeline :mcp do
    plug GoodBaseWeb.MCP.LoadAccount
  end

  scope "/", GoodBaseWeb do
    pipe_through :browser

    @home_page Application.compile_env(:goodbase_web, :home_page)
    case @home_page do
      nil ->
        get "/", PageController, :home

      {:redirect, path} when is_binary(path) ->
        get "/", HomeRedirectController, :index

      {:controller, module, action} ->
        scope "/", alias: false do
          get "/", module, action
        end

      {:live, _, _} ->
        :ok

      {:live, _, _, _} ->
        :ok

      other ->
        raise ArgumentError, "invalid :home_page: #{inspect(other)}"
    end

    get "/storage/files/:token", StorageController, :show
  end

  get "/auth/status", GoodBaseWeb.SessionStatusController, :show

  scope "/notifications/unsubscribe", GoodBaseWeb do
    pipe_through :notification_unsubscribe

    get "/:token", NotificationUnsubscribeController, :show
    post "/:token", NotificationUnsubscribeController, :create
  end

  get "/health/ready", GoodBaseWeb.ReadinessController, :show

  ## Public inbound webhook receiver hook (no session, CSRF, CORS, or API key).
  ## Forwards to `config :goodbase_web, :webhook_receiver_plug`; answers 404 when unset.

  scope "/webhooks/in" do
    get "/*path", GoodBaseWeb.WebhookReceiver, :handshake
    post "/*path", GoodBaseWeb.WebhookReceiver, :receive
  end

  if Application.compile_env(:goodbase, [GoodBase.Oauth, :enabled], true) do
    scope "/", GoodBaseWeb.Oauth do
      pipe_through :oauth_public

      get "/.well-known/oauth-protected-resource/api/v1",
          MetadataController,
          :api_protected_resource

      get "/.well-known/oauth-authorization-server", MetadataController, :authorization_server

      options "/.well-known/*path", MetadataController, :options
    end

    # OAuth token endpoints. Unauthenticated callers present a code, a refresh
    # token or client credentials, so there is no session and no CSRF check.
    scope "/oauth", GoodBaseWeb.Oauth do
      pipe_through [:oauth_public, :oauth_json]

      post "/register", RegisterController, :register
      post "/token", TokenController, :token
      post "/revoke", RevokeController, :revoke
      post "/introspect", IntrospectController, :introspect
      options "/register", RegisterController, :options
      options "/token", TokenController, :options
      options "/revoke", RevokeController, :options
    end

    # The authorize endpoint is a browser page for a signed-in user.
    # :require_authenticated_user sends guests to log in and brings them back.
    scope "/oauth", GoodBaseWeb.Oauth do
      pipe_through [:browser, :require_authenticated_user, :refuse_while_impersonating]

      get "/authorize", AuthorizeController, :authorize
    end
  end

  if Application.compile_env(:goodbase, [GoodBase.MCP, :enabled], true) do
    scope "/accounts/:account_slug" do
      pipe_through :mcp

      # Every method goes to one plug: Arbor answers the ones MCP does not use.
      match :*, "/mcp", GoodBaseWeb.MCP.AuthPlug, []
    end

    scope "/admin" do
      match :*, "/mcp", GoodBaseWeb.MCP.AuthPlug, mode: :admin
    end

    if Application.compile_env(:goodbase, [GoodBase.Oauth, :enabled], true) do
      scope "/", GoodBaseWeb.Oauth do
        pipe_through :oauth_public

        get "/.well-known/oauth-protected-resource/accounts/:account_slug/mcp",
            MetadataController,
            :protected_resource

        get "/accounts/:account_slug/mcp/.well-known/oauth-protected-resource",
            MetadataController,
            :protected_resource

        get "/.well-known/oauth-protected-resource/admin/mcp",
            MetadataController,
            :admin_protected_resource

        get "/admin/mcp/.well-known/oauth-protected-resource",
            MetadataController,
            :admin_protected_resource

        get "/.well-known/oauth-authorization-server/accounts/:account_slug/mcp",
            MetadataController,
            :authorization_server

        get "/accounts/:account_slug/mcp/.well-known/oauth-authorization-server",
            MetadataController,
            :authorization_server

        get "/.well-known/oauth-authorization-server/admin/mcp",
            MetadataController,
            :admin_authorization_server

        get "/admin/mcp/.well-known/oauth-authorization-server",
            MetadataController,
            :admin_authorization_server

        options "/accounts/:account_slug/mcp/.well-known/*path", MetadataController, :options
        options "/admin/mcp/.well-known/*path", MetadataController, :options
      end

      # An account's own authorization server (its issuer is the account's MCP
      # URL). These bind every request to that URL, so a client that sends no
      # RFC 8707 `resource` still gets a token for this account only.
      scope "/accounts/:account_slug/oauth", GoodBaseWeb.Oauth do
        pipe_through [:oauth_public, :oauth_json]

        post "/token", TokenController, :token
        options "/token", TokenController, :options
      end

      scope "/admin/oauth", GoodBaseWeb.Oauth do
        pipe_through [:oauth_public, :oauth_json]

        post "/token", TokenController, :token, private: %{oauth_target: :admin}
        options "/token", TokenController, :options
      end

      scope "/accounts/:account_slug/oauth", GoodBaseWeb.Oauth do
        pipe_through [:browser, :require_authenticated_user, :refuse_while_impersonating]

        get "/authorize", AuthorizeController, :authorize
      end

      scope "/admin/oauth", GoodBaseWeb.Oauth do
        pipe_through [:browser, :require_authenticated_user, :refuse_while_impersonating]

        get "/authorize", AuthorizeController, :authorize, private: %{oauth_target: :admin}
      end
    end
  end

  ## API

  scope "/api/v1" do
    pipe_through :api

    get "/openapi", OpenApiSpex.Plug.RenderSpec, []
    get "/docs", OpenApiSpex.Plug.SwaggerUI, path: "/api/v1/openapi"
  end

  scope "/api/v1", GoodBaseWeb.Api.V1 do
    pipe_through [:api, :api_authenticated]

    get "/accounts", AccountController, :index
    get "/plugins", PluginController, :index
    get "/plugins/:id/reads/:operation", PluginController, :read
    post "/plugins/:id/actions/:operation", PluginController, :run
    get "/plugin-management", PluginController, :installed
    get "/plugin-management/:id", PluginController, :show
    patch "/plugin-management/:id", PluginController, :update
    post "/socket_token", SocketTokenController, :create
    get "/me", MeController, :show
    get "/me/preferences", PreferencesController, :show
    patch "/me/preferences", PreferencesController, :update
    get "/account/profile", AccountProfiles.AccountController, :profile
    get "/account/usage", AccountProfiles.AccountController, :usage
    get "/account/openapi", AccountProfiles.AccountController, :openapi
    post "/admin/account-profiles/query", AccountProfiles.AdminController, :query
    post "/admin/account-profiles/preview", AccountProfiles.AdminController, :preview
    post "/admin/account-profiles/apply", AccountProfiles.AdminController, :apply
    get "/admin/users", Admin.UserController, :index
    get "/admin/users/:id_or_email", Admin.UserController, :show
    get "/admin/feature-flags", Admin.FeatureFlagController, :index
    post "/admin/feature-flags", Admin.FeatureFlagController, :create
    get "/admin/feature-flags/:name", Admin.FeatureFlagController, :show
    patch "/admin/feature-flags/:name", Admin.FeatureFlagController, :update
    delete "/admin/feature-flags/:name", Admin.FeatureFlagController, :delete
    put "/admin/feature-flags/:name/enabled", Admin.FeatureFlagController, :set_enabled
    put "/admin/feature-flags/:name/rollout", Admin.FeatureFlagController, :set_rollout
    get "/admin/feature-flags/:name/evaluation", Admin.FeatureFlagController, :evaluate

    put "/admin/feature-flags/:name/accounts/:slug",
        Admin.FeatureFlagOverrideController,
        :set_account

    delete "/admin/feature-flags/:name/accounts/:slug",
           Admin.FeatureFlagOverrideController,
           :clear_account

    put "/admin/feature-flags/:name/users/:email", Admin.FeatureFlagOverrideController, :set_user

    delete "/admin/feature-flags/:name/users/:email",
           Admin.FeatureFlagOverrideController,
           :clear_user

    put "/admin/feature-flags/:name/groups/:key", Admin.FeatureFlagOverrideController, :set_group

    delete "/admin/feature-flags/:name/groups/:key",
           Admin.FeatureFlagOverrideController,
           :clear_group

    get "/admin/feature-flag-groups", Admin.FeatureFlagController, :groups
    get "/admin/settings", Admin.SettingController, :index
    patch "/admin/settings", Admin.SettingController, :update
    get "/admin/settings/:key", Admin.SettingController, :show
    get "/account/settings", AccountSettingsController, :show
    patch "/account/settings", AccountSettingsController, :update
    get "/me/notifications", NotificationController, :index
    post "/me/notifications/read", NotificationController, :read
    put "/me/push-devices/:installation_id", PushDeviceController, :update
    delete "/me/push-devices/:installation_id", PushDeviceController, :delete
    get "/me/notification-preferences", NotificationPreferenceController, :show
    patch "/me/notification-preferences", NotificationPreferenceController, :update
    get "/me/notification-digest", NotificationDigestController, :show
    patch "/me/notification-digest", NotificationDigestController, :update
    get "/notification-kinds", NotificationKindController, :index
    get "/files", FileController, :index
    post "/files", FileController, :create
    post "/files/presign", FileController, :presign
    get "/files/:id", FileController, :show
    get "/files/:id/url", FileController, :url
    post "/files/:id/confirm", FileController, :confirm
    delete "/files/:id", FileController, :delete
    get "/service-accounts", ServiceAccountController, :index
    post "/service-accounts", ServiceAccountController, :create
    get "/service-accounts/:id", ServiceAccountController, :show
    patch "/service-accounts/:id", ServiceAccountController, :update
    put "/service-accounts/:id/permissions", ServiceAccountController, :update_permissions
    post "/service-accounts/:id/suspend", ServiceAccountController, :suspend
    post "/service-accounts/:id/resume", ServiceAccountController, :resume
    post "/service-accounts/:id/revoke", ServiceAccountController, :revoke
    get "/service-accounts/:id/credentials", ServiceAccountController, :credentials
    post "/service-accounts/:id/credentials", ServiceAccountController, :create_credential

    delete "/service-accounts/:id/credentials/:credential_id",
           ServiceAccountController,
           :revoke_credential
  end

  # A browser asks before a cross-origin call that carries an Authorization
  # header. CORSPlug answers that preflight for every API path.
  for prefix <- GoodBaseWeb.ApiRouter.prefixes() do
    unless Regex.match?(~r"^/api/[a-zA-Z0-9_-]+$", prefix),
      do: raise(ArgumentError, "invalid API prefix: #{inspect(prefix)}")

    scope prefix do
      pipe_through :api
      options "/*path", GoodBaseWeb.ApiCors, :preflight
      match :*, "/*path", GoodBaseWeb.ApiRouter, [], log: false
    end
  end

  # Enable LiveDashboard and Swoosh mailbox preview in development
  if Application.compile_env(:goodbase_web, :dev_routes) do
    # If you want to use the LiveDashboard in production, you should put
    # it behind authentication and allow only admins to access it.
    # If your application does not have an admins-only section yet,
    # you can use Plug.BasicAuth to set up some basic authentication
    # as long as you are also using SSL (which you should anyway).
    import Phoenix.LiveDashboard.Router

    scope "/dev" do
      pipe_through :browser

      live_dashboard "/dashboard",
        metrics: GoodBaseWeb.Telemetry,
        additional_pages:
          GoodBaseWeb.LiveDashboard.additional_pages(
            Application.compile_env(:goodbase_web, :extra_live_dashboard_pages, [])
          )

      forward "/mailbox", Plug.Swoosh.MailboxPreview
    end
  end

  ## Account dashboard

  # The account's home page. A user app replaces it with its own LiveView:
  # `config :goodbase_web, :dashboard_home, MyAppWeb.HomeLive`. It is read at
  # compile time and only as an atom, so upstream never depends on the user
  # app's code; `alias: false` keeps the scope from prefixing it.
  @dashboard_home Application.compile_env(
                    :goodbase_web,
                    :dashboard_home,
                    GoodBaseWeb.DashboardLive
                  )

  account_scope GoodBaseWeb do
    live "/plugin-rules", PluginRulesLive, :index
    live "/plugin-rules/new", PluginRulesLive, :new
    live "/plugin-rules/:id/edit", PluginRulesLive, :edit

    live "/plugins", PluginsLive, :index
    live "/plugins/:plugin_id/pages/:page", PluginPageLive, :show
    live "/plugins/:plugin_id", PluginsLive, :show

    scope "/", alias: false do
      live "/", @dashboard_home, :index
    end

    live "/users", AccountUsersLive, :index
    live "/users/new", AccountUsersLive, :new
    live "/users/:id/roles", AccountUsersLive, :edit_roles
    live "/roles", AccountRolesLive, :index
    live "/roles/new", AccountRolesLive, :new
    live "/roles/:id/edit", AccountRolesLive, :edit
    live "/service-accounts", ServiceAccountsLive, :index
    live "/service-accounts/new", ServiceAccountsLive, :new
    live "/service-accounts/:id", ServiceAccountsLive, :show
    live "/service-accounts/:id/edit", ServiceAccountsLive, :edit
    live "/service-accounts/:id/permissions", ServiceAccountsLive, :permissions
    live "/service-accounts/:id/credentials/new", ServiceAccountsLive, :new_credential

    if Application.compile_env(:goodbase, [GoodBase.MCP, :enabled], true) do
      live "/mcp", MCPLive, :index
    end

    live "/notifications", NotificationsLive, :index
    live "/notifications/:id/open", NotificationsLive, :open
    live "/profile", AccountProfileLive.Index, :index
    live "/settings", AccountSettingsLive, :edit
    live "/settings/notifications", NotificationSettingsLive, :index

    post "/impersonation", ImpersonationController, :create
  end

  scope "/", GoodBaseWeb do
    pipe_through [:browser, :require_authenticated_user]

    get "/dashboard", DashboardRedirectController, :index
    # Outside /admin and any account, so it works for every kind and after
    # the target lost access.
    delete "/impersonation", ImpersonationController, :delete
  end

  ## Admin: screens for the people who operate the installation.
  #
  # A signed-out user is sent to log in. A signed-in user who is not a
  # superadmin gets a 404, so these routes do not reveal that they exist.

  admin_scope GoodBaseWeb.Admin do
    live "/plugins", PluginsLive, :index
    live "/debug-log", DebugLogLive.Index, :index
    live "/debug-log/:id", DebugLogLive.Show, :show
    live "/caches", CachesLive, :index
    live "/cluster", ClusterLive, :index
    live "/account-profiles", AccountProfilesLive.Index, :index
    live "/data-migrations", DataMigrationsLive.Index, :index
    live "/units", UnitsLive.Index, :index
    live "/units/:id", UnitsLive.Show, :show
    live "/feature-flags", FeatureFlagsLive.Index, :index
    live "/feature-flags/:id", FeatureFlagsLive.Show, :show
    live "/templates", TemplatesLive.Index, :index
    # Before :key: template keys hold a ":", so "layout" is never one.
    live "/templates/layout", TemplatesLive.EmailLayout, :edit
    live "/templates/:key", TemplatesLive.Edit, :edit
    live "/accounts", AccountsLive.Index, :index
    live "/accounts/:id", AccountsLive.Show, :show
    live "/users", UsersLive.Index, :index
    live "/users/:id", UsersLive.Show, :show
    live "/api-keys", ApiKeysLive, :index
    live "/api-keys/new", ApiKeysLive, :new
    live "/files", FilesLive.Index, :index
    live "/workflows", WorkflowsLive.Index, :index
    live "/workflows/runs", WorkflowsLive.Runs, :index
    live "/workflows/runs/:id", WorkflowsLive.Show, :show
    live "/settings", SettingsLive, :index
    live "/setup", SetupLive, :index
    live "/components", ComponentsLive, :index
  end

  scope "/admin", GoodBaseWeb do
    pipe_through [:browser, :require_authenticated_user, :require_superadmin]

    get "/email-templates", Admin.TemplatesRedirectController, :index
    get "/email-templates/layout", Admin.TemplatesRedirectController, :layout
    get "/email-templates/:key", Admin.TemplatesRedirectController, :edit
    post "/users/:id/impersonation", ImpersonationController, :create_installation
  end

  if Application.compile_env(:goodbase_web, :admin_live_dashboard, false) do
    import Phoenix.LiveDashboard.Router

    scope "/admin" do
      pipe_through [:browser, :require_authenticated_user, :require_superadmin]

      live_dashboard "/live-dashboard",
        metrics: GoodBaseWeb.Telemetry,
        additional_pages:
          GoodBaseWeb.LiveDashboard.additional_pages(
            Application.compile_env(:goodbase_web, :extra_live_dashboard_pages, [])
          ),
        live_session_name: :admin_dashboard,
        on_mount: [
          {GoodBaseWeb.UserAuth, :require_authenticated},
          {GoodBaseWeb.UserAuth, :require_superadmin},
          {GoodBaseWeb.ConfiguredOnMount, :admin_on_mount}
        ]
    end
  end

  ## Authentication routes

  scope "/", GoodBaseWeb do
    # Credentials and OAuth grants would outlive an impersonation as its target.
    pipe_through [:browser, :require_authenticated_user, :refuse_while_impersonating]

    live_session :require_authenticated_user,
      on_mount: [
        {GoodBaseWeb.UserAuth, :require_authenticated},
        {GoodBaseWeb.UserAuth, :refuse_while_impersonating},
        {GoodBaseWeb.ConfiguredOnMount, :user_on_mount}
      ] do
      live "/users/settings", UserLive.Settings, :edit
      live "/users/settings/confirm-email/:token", UserLive.Settings, :confirm_email

      if Application.compile_env(:goodbase, [GoodBase.Oauth, :enabled], true) do
        live "/oauth/consent", Oauth.ConsentLive, :show
      end
    end

    post "/users/update-password", UserSessionController, :update_password
  end

  scope "/", GoodBaseWeb do
    pipe_through [:browser]

    live_session :current_user,
      on_mount: [
        {GoodBaseWeb.UserAuth, :mount_current_scope},
        {GoodBaseWeb.ConfiguredOnMount, :public_on_mount}
      ] do
      scope "/", alias: false do
        case @home_page do
          {:live, module, action} -> live "/", module, action
          {:live, module, action, opts} -> live "/", module, action, opts
          _ -> :ok
        end
      end

      live "/users/register", UserLive.Registration, :new
      live "/users/log-in", UserLive.Login, :new
      live "/users/log-in/:token", UserLive.Confirmation, :new
      live "/users/confirm", UserLive.ResendConfirmation, :new
      live "/users/confirm/:token", UserLive.ConfirmEmail, :edit
      live "/users/reset-password", UserLive.ForgotPassword, :new
      live "/users/reset-password/:token", UserLive.ResetPassword, :edit
    end

    post "/users/register", UserSessionController, :register
    post "/users/log-in", UserSessionController, :create
    delete "/users/log-out", UserSessionController, :delete
  end

  # A user app's browser routes live in its own router, named by
  # `config :goodbase_web, :browser_router` (see `GoodBaseWeb.BrowserRouter`).
  # Every /dashboard and /admin request that no route above takes goes there,
  # so these stay last. Only those two prefixes, so `~p` still checks every
  # other path.
  match :*, "/dashboard/*path", GoodBaseWeb.BrowserRouter, []
  match :*, "/admin/*path", GoodBaseWeb.BrowserRouter, []
end
