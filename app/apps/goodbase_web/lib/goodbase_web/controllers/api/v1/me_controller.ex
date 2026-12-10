defmodule GoodBaseWeb.Api.V1.MeController do
  @moduledoc """
  Tells the caller who their API key acts as. The reference API controller:
  operations are declared beside the action, and errors go through the
  fallback controller.
  """
  use GoodBaseWeb, :controller
  use OpenApiSpex.ControllerSpecs
  use GoodBaseWeb.ApiAccess

  alias GoodBaseWeb.Schemas.{ErrorResponse, MeResponse}

  action_fallback GoodBaseWeb.FallbackController

  tags(["Identity"])

  access(:show, scope: :read, permission: nil)

  operation(:show,
    summary: "Who this API key acts as",
    description: "The user, account and permissions behind the key in the request.",
    responses: [
      ok: {"The key's identity", "application/json", MeResponse},
      unauthorized: {"Missing or invalid API key", "application/json", ErrorResponse}
    ]
  )

  @doc """
  Renders the user, account, key and permissions the request's key stands for.
  """
  def show(conn, _params) do
    %{current_api_key: api_key, current_scope: scope} = conn.assigns

    json(conn, %{
      data: %{
        user: %{id: scope.user.id, email: scope.user.email, time_zone: scope.user.time_zone},
        account: %{
          id: scope.account.id,
          name: scope.account.name,
          slug: scope.account.slug,
          time_zone: scope.account.time_zone
        },
        api_key: %{
          id: api_key.id,
          name: api_key.name,
          scopes: api_key.scopes,
          expires_at: api_key.expires_at
        },
        owner: scope.owner?,
        permissions: Enum.sort(scope.permissions)
      }
    })
  end
end
