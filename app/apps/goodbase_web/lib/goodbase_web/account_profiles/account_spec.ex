defmodule GoodBaseWeb.AccountProfiles.AccountSpec do
  @moduledoc "A private OpenAPI operation view for the resolved account and credential."
  alias GoodBase.AccountProfiles.Store
  alias GoodBase.Authorization.Rule
  alias GoodBaseWeb.AccountProfiles.ApiOperations
  alias GoodBaseWeb.{ApiRouter, ApiSpec}

  @doc "Render without allowing shared or browser cache reuse."
  def render(conn) do
    conn
    |> Plug.Conn.put_resp_header("cache-control", "private, no-store")
    |> Phoenix.Controller.json(spec(conn))
  end

  @doc """
  Keep only the account operations this caller may use: a service account sees
  those that accept service accounts and whose permission it holds. The
  canonical schema is unchanged.
  """
  def spec(conn) do
    scope = conn.assigns.current_scope
    granted = conn.assigns.current_auth.scopes
    layers = Store.layers(scope.account.id, DateTime.utc_now())

    ids =
      for {op, rule, controller, action} <- ApiOperations.entries(),
          Rule.scope_granted?(rule, granted),
          ApiRouter.permitted?(rule, scope, {controller, action}),
          ApiOperations.credential?(conn, controller, action),
          ApiOperations.exposed?(op, layers),
          into: MapSet.new(),
          do: op.id

    spec = ApiSpec.spec()

    paths =
      for {path, item} <- spec.paths,
          permitted = filter(item, ids),
          permitted != [],
          into: %{},
          do: {path, struct(OpenApiSpex.PathItem, permitted)}

    %{spec | paths: paths}
  end

  defp filter(item, ids) do
    for {verb, %OpenApiSpex.Operation{} = op} <- Map.from_struct(item),
        MapSet.member?(ids, op.operationId),
        do: {verb, op}
  end
end
