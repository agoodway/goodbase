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
    plug CORSPlug, GoodBaseWeb.ApiCors.options()
    plug OpenApiSpex.Plug.PutApiSpec, module: GoodBaseWeb.ApiSpec
  end

  # `:api_authenticated`, shared with a user app's API router.
  require GoodBaseWeb.ApiRouter
  GoodBaseWeb.ApiRouter.pipelines()

  # The unsubscribe link in notification emails. :browser without CSRF
  # protection: a mail client's one-click POST carries no CSRF token, and the
  # signed token in the path is what authorizes it. .sobelow-skips holds
  # Sobelow's CSRF finding for this pipeline by line number; after moving it,
  # empty that file and run `mix sobelow --root apps/goodbase_web --config --mark-skip-all`.
  pipeline :notification_unsubscribe do
    plug :accepts, ["html"]
    plug :fetch_session
    plug :fetch_live_flash
    plug :put_root_layout, html: {GoodBaseWeb.Layouts, :root}
    plug :put_secure_browser_headers
    plug :fetch_current_scope_for_user
  end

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

    get "/", PageController, :home
    get "/storage/files/:token", StorageController, :show
  end

  scope "/notifications/unsubscribe", GoodBaseWeb do
    pipe_through :notification_unsubscribe

    get "/:token", NotificationUnsubscribeController, :show
    post "/:token", NotificationUnsubscribeController, :create
  end

  ## Public inbound webhook receiver hook (no session, CSRF, CORS, or API key).
  ## Forwards to `config :goodbase_web, :webhook_receiver_plug`; answers 404 when unset.

  scope "/webhooks/in" do
    post "/*path", GoodBaseWeb.WebhookReceiver, []
  end

  ## MCP and OAuth for MCP clients. Switched off with `config :goodbase, GoodBase.MCP, enabled: false`.

  if Application.compile_env(:goodbase, [GoodBase.MCP, :enabled], true) do
    scope "/accounts/:account_slug" do
      pipe_through :mcp

      # Every method goes to one plug: Arbor answers the ones MCP does not use.
      match :*, "/mcp", GoodBaseWeb.MCP.AuthPlug, []
    end

    scope "/admin" do
      match :*, "/mcp", GoodBaseWeb.MCP.AuthPlug, mode: :admin
    end

    # OAuth discovery documents (RFC 9728 and RFC 8414). Clients probe several
    # spellings of the authorization-server URL.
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

      get "/.well-known/oauth-authorization-server", MetadataController, :authorization_server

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

      options "/.well-known/*path", MetadataController, :options
      options "/accounts/:account_slug/mcp/.well-known/*path", MetadataController, :options
      options "/admin/mcp/.well-known/*path", MetadataController, :options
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

    # The authorize endpoint is a browser page for a signed-in user.
    # :require_authenticated_user sends guests to log in and brings them back.
    scope "/oauth", GoodBaseWeb.Oauth do
      pipe_through [:browser, :require_authenticated_user, :refuse_while_impersonating]

      get "/authorize", AuthorizeController, :authorize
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

  ## API

  scope "/api/v1" do
    pipe_through :api

    get "/openapi", OpenApiSpex.Plug.RenderSpec, []
    get "/docs", OpenApiSpex.Plug.SwaggerUI, path: "/api/v1/openapi"
  end

  scope "/api/v1", GoodBaseWeb.Api.V1 do
    pipe_through [:api, :api_authenticated]

    get "/me", MeController, :show
    get "/me/preferences", PreferencesController, :show
    patch "/me/preferences", PreferencesController, :update
    get "/account/settings", AccountSettingsController, :show
    patch "/account/settings", AccountSettingsController, :update
    get "/me/notifications", NotificationController, :index
    post "/me/notifications/read", NotificationController, :read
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
  end

  # A browser asks before a cross-origin call that carries an Authorization
  # header. CORSPlug answers that preflight for every API path.
  scope "/api/v1" do
    pipe_through :api

    options "/*path", GoodBaseWeb.ApiCors, :preflight
  end

  # A user app's API routes live in its own router, named by
  # `config :goodbase_web, :api_router` (see `GoodBaseWeb.ApiRouter`), not in
  # this file. Every /api/v1 request that no route above takes goes there. It
  # stays last among the API routes, so upstream routes and the preflight win.
  scope "/" do
    pipe_through :api

    forward "/api/v1", GoodBaseWeb.ApiRouter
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

      live_dashboard "/dashboard", metrics: GoodBaseWeb.Telemetry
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
    scope "/", alias: false do
      live "/", @dashboard_home, :index
    end

    live "/users", AccountUsersLive, :index
    live "/users/new", AccountUsersLive, :new
    live "/users/:id/roles", AccountUsersLive, :edit_roles
    live "/roles", AccountRolesLive, :index
    live "/roles/new", AccountRolesLive, :new
    live "/roles/:id/edit", AccountRolesLive, :edit
    live "/api-keys", ApiKeysLive, :index
    live "/api-keys/new", ApiKeysLive, :new

    if Application.compile_env(:goodbase, [GoodBase.MCP, :enabled], true) do
      live "/mcp", MCPLive, :index
    end

    live "/notifications", NotificationsLive, :index
    live "/notifications/:id/open", NotificationsLive, :open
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
    live "/debug-log", DebugLogLive.Index, :index
    live "/debug-log/:id", DebugLogLive.Show, :show
    live "/feature-flags", FeatureFlagsLive.Index, :index
    live "/feature-flags/:id", FeatureFlagsLive.Show, :show
    live "/email-templates", EmailTemplatesLive.Index, :index
    # Before :key: template keys hold a ":", so "layout" is never one.
    live "/email-templates/layout", EmailTemplatesLive.Layout, :edit
    live "/email-templates/:key", EmailTemplatesLive.Edit, :edit
    live "/users", UsersLive.Index, :index
    live "/files", FilesLive.Index, :index
    live "/workflows", WorkflowsLive.Index, :index
    live "/workflows/runs", WorkflowsLive.Runs, :index
    live "/workflows/runs/:id", WorkflowsLive.Show, :show
    live "/settings", SettingsLive, :index
    live "/components", ComponentsLive, :index
  end

  scope "/admin", GoodBaseWeb do
    pipe_through [:browser, :require_authenticated_user, :require_superadmin]

    post "/users/:id/impersonation", ImpersonationController, :create_installation
  end

  ## Authentication routes

  scope "/", GoodBaseWeb do
    # Credentials and OAuth grants would outlive an impersonation as its target.
    pipe_through [:browser, :require_authenticated_user, :refuse_while_impersonating]

    live_session :require_authenticated_user,
      on_mount: [
        {GoodBaseWeb.UserAuth, :require_authenticated},
        {GoodBaseWeb.UserAuth, :refuse_while_impersonating}
      ] do
      live "/users/settings", UserLive.Settings, :edit
      live "/users/settings/confirm-email/:token", UserLive.Settings, :confirm_email

      if Application.compile_env(:goodbase, [GoodBase.MCP, :enabled], true) do
        live "/oauth/consent", Oauth.ConsentLive, :show
      end
    end

    post "/users/update-password", UserSessionController, :update_password
  end

  scope "/", GoodBaseWeb do
    pipe_through [:browser]

    live_session :current_user,
      on_mount: [{GoodBaseWeb.UserAuth, :mount_current_scope}] do
      live "/users/register", UserLive.Registration, :new
      live "/users/log-in", UserLive.Login, :new
      live "/users/log-in/:token", UserLive.Confirmation, :new
    end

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
