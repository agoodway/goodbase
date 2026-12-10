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
end
