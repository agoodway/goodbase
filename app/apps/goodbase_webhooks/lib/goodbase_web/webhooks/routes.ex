defmodule GoodBaseWeb.Webhooks.Routes do
  @moduledoc """
  Route macros a product calls from its own routers to serve webhooks. The
  browser and API router slots belong to the product, so the webhooks app
  cannot take them.

      defmodule MyAppWeb.Router do
        use GoodBaseWeb.BrowserRouter
        import GoodBaseWeb.Webhooks.Routes

        account_scope MyAppWeb do
          webhook_routes()
        end
      end

      defmodule MyAppWeb.ApiRouter do
        use GoodBaseWeb.ApiRouter
        import GoodBaseWeb.Webhooks.Routes

        webhook_api_routes()
      end

  Both reset the scope's alias, so the routes name the webhooks modules
  whatever alias the surrounding scope has. Call `webhook_api_routes/0` at
  the top level of the API router: its paths start with `/api/v1`.
  """

  @doc "The settings pages, under the account scope (`/dashboard/accounts/:account_slug/webhooks`)."
  defmacro webhook_routes do
    quote do
      scope "/", alias: false do
        live "/webhooks", GoodBaseWeb.Webhooks.EndpointsLive, :index
        live "/webhooks/new", GoodBaseWeb.Webhooks.EndpointsLive, :new
        live "/webhooks/:id", GoodBaseWeb.Webhooks.EndpointLive, :show
        live "/webhooks/:id/edit", GoodBaseWeb.Webhooks.EndpointLive, :edit

        live "/webhooks/:id/deliveries/:delivery_id",
             GoodBaseWeb.Webhooks.EndpointLive,
             :delivery
      end
    end
  end

  @doc """
  Account-scoped inbound webhook pages, under `account_scope`
  (`/dashboard/accounts/:account_slug/webhooks/inbound`).

  When mounting alongside `webhook_routes/0`, call
  `account_inbound_webhook_routes/0` before `webhook_routes/0` so
  `/webhooks/inbound` matches ahead of `/webhooks/:id`.
  """
  defmacro account_inbound_webhook_routes do
    quote do
      scope "/", alias: false do
        live "/webhooks/inbound", GoodBaseWeb.Webhooks.Inbound.AccountEndpointsLive, :index
        live "/webhooks/inbound/new", GoodBaseWeb.Webhooks.Inbound.AccountEndpointsLive, :new
        live "/webhooks/inbound/:id", GoodBaseWeb.Webhooks.Inbound.AccountEndpointLive, :show
        live "/webhooks/inbound/:id/edit", GoodBaseWeb.Webhooks.Inbound.AccountEndpointLive, :edit

        live "/webhooks/inbound/:id/events/:event_id",
             GoodBaseWeb.Webhooks.Inbound.AccountEndpointLive,
             :event
      end
    end
  end

  @doc "Superadmin inbound webhook pages, under `admin_scope` (`/admin/inbound-webhooks`)."
  defmacro inbound_webhook_admin_routes do
    quote do
      scope "/", alias: false do
        live "/inbound-webhooks", GoodBaseWeb.Webhooks.Inbound.EndpointsLive, :index
        live "/inbound-webhooks/new", GoodBaseWeb.Webhooks.Inbound.EndpointsLive, :new
        live "/inbound-webhooks/:id", GoodBaseWeb.Webhooks.Inbound.EndpointLive, :show
        live "/inbound-webhooks/:id/edit", GoodBaseWeb.Webhooks.Inbound.EndpointLive, :edit

        live "/inbound-webhooks/:id/events/:event_id",
             GoodBaseWeb.Webhooks.Inbound.EndpointLive,
             :event
      end
    end
  end

  @doc "The `/api/v1` operations, piped through `:api_authenticated`."
  defmacro webhook_api_routes do
    quote do
      scope "/api/v1", alias: false do
        pipe_through :api_authenticated

        get "/webhook-event-types", GoodBaseWeb.Webhooks.Api.EventTypeController, :index

        get "/webhook-endpoints", GoodBaseWeb.Webhooks.Api.EndpointController, :index
        post "/webhook-endpoints", GoodBaseWeb.Webhooks.Api.EndpointController, :create
        get "/webhook-endpoints/:id", GoodBaseWeb.Webhooks.Api.EndpointController, :show
        patch "/webhook-endpoints/:id", GoodBaseWeb.Webhooks.Api.EndpointController, :update
        delete "/webhook-endpoints/:id", GoodBaseWeb.Webhooks.Api.EndpointController, :delete
        post "/webhook-endpoints/:id/test", GoodBaseWeb.Webhooks.Api.EndpointController, :test

        get "/webhook-endpoints/:id/secret",
            GoodBaseWeb.Webhooks.Api.EndpointSecretController,
            :show

        post "/webhook-endpoints/:id/secret/rotate",
             GoodBaseWeb.Webhooks.Api.EndpointSecretController,
             :rotate

        get "/webhook-deliveries", GoodBaseWeb.Webhooks.Api.DeliveryController, :index
        get "/webhook-deliveries/:id", GoodBaseWeb.Webhooks.Api.DeliveryController, :show

        post "/webhook-deliveries/:id/redeliver",
             GoodBaseWeb.Webhooks.Api.DeliveryController,
             :redeliver
      end
    end
  end

  @doc "Superadmin inbound webhook `/api/v1/admin/inbound-webhooks` operations, piped through `:api_authenticated`."
  defmacro inbound_webhook_api_routes do
    quote do
      scope "/api/v1/admin/inbound-webhooks", alias: false do
        pipe_through :api_authenticated

        get "/handlers", GoodBaseWeb.Webhooks.Inbound.Api.HandlerController, :index

        get "/endpoints", GoodBaseWeb.Webhooks.Inbound.Api.EndpointController, :index
        post "/endpoints", GoodBaseWeb.Webhooks.Inbound.Api.EndpointController, :create
        get "/endpoints/:id", GoodBaseWeb.Webhooks.Inbound.Api.EndpointController, :show
        patch "/endpoints/:id", GoodBaseWeb.Webhooks.Inbound.Api.EndpointController, :update
        delete "/endpoints/:id", GoodBaseWeb.Webhooks.Inbound.Api.EndpointController, :delete

        get "/endpoints/:id/secret",
            GoodBaseWeb.Webhooks.Inbound.Api.EndpointSecretController,
            :show

        post "/endpoints/:id/secret/rotate",
             GoodBaseWeb.Webhooks.Inbound.Api.EndpointSecretController,
             :rotate

        get "/events", GoodBaseWeb.Webhooks.Inbound.Api.EventController, :index
        get "/events/:id", GoodBaseWeb.Webhooks.Inbound.Api.EventController, :show
        post "/events/:id/replay", GoodBaseWeb.Webhooks.Inbound.Api.EventController, :replay
      end
    end
  end

  @doc "Account-scoped inbound webhook `/api/v1/inbound-webhooks` operations, piped through `:api_authenticated`."
  defmacro account_inbound_webhook_api_routes do
    quote do
      scope "/api/v1/inbound-webhooks", alias: false do
        pipe_through :api_authenticated

        get "/handlers", GoodBaseWeb.Webhooks.Inbound.Api.AccountHandlerController, :index

        get "/endpoints", GoodBaseWeb.Webhooks.Inbound.Api.AccountEndpointController, :index
        post "/endpoints", GoodBaseWeb.Webhooks.Inbound.Api.AccountEndpointController, :create
        get "/endpoints/:id", GoodBaseWeb.Webhooks.Inbound.Api.AccountEndpointController, :show

        patch "/endpoints/:id",
              GoodBaseWeb.Webhooks.Inbound.Api.AccountEndpointController,
              :update

        delete "/endpoints/:id",
               GoodBaseWeb.Webhooks.Inbound.Api.AccountEndpointController,
               :delete

        get "/endpoints/:id/secret",
            GoodBaseWeb.Webhooks.Inbound.Api.AccountEndpointSecretController,
            :show

        post "/endpoints/:id/secret/rotate",
             GoodBaseWeb.Webhooks.Inbound.Api.AccountEndpointSecretController,
             :rotate

        get "/endpoints/:endpoint_id/grants",
            GoodBaseWeb.Webhooks.Inbound.Api.AccountGrantController,
            :index

        post "/endpoints/:endpoint_id/grants",
             GoodBaseWeb.Webhooks.Inbound.Api.AccountGrantController,
             :create

        post "/endpoints/:endpoint_id/grants/:grant_id/revoke",
             GoodBaseWeb.Webhooks.Inbound.Api.AccountGrantController,
             :revoke

        get "/events", GoodBaseWeb.Webhooks.Inbound.Api.AccountEventController, :index
        get "/events/:id", GoodBaseWeb.Webhooks.Inbound.Api.AccountEventController, :show

        post "/events/:id/replay",
             GoodBaseWeb.Webhooks.Inbound.Api.AccountEventController,
             :replay
      end
    end
  end
end
