defmodule GoodBaseWeb.Api.V1.MeController do
  @moduledoc """
  Tells the caller who their credential acts as: a user or a service account.
  The reference API controller: operations are declared beside the action, and
  errors go through the fallback controller.
  """
  use GoodBaseWeb, :controller
  use OpenApiSpex.ControllerSpecs
  use GoodBaseWeb.ApiAccess

  alias GoodBaseWeb.Schemas.{ErrorResponse, MeResponse}

  action_fallback GoodBaseWeb.FallbackController

  tags(["Identity"])

  access(:show, scope: :read, permission: nil, service_account: true)

  operation(:show,
    summary: "Who this credential acts as",
    "x-goodbase": %{kind: "query", resource: "me", cache: %{persist: true}},
    description:
      "The user or service account, the account, the credential and the permissions behind the request.",
    responses: [
      ok: {"The caller's identity", "application/json", MeResponse},
      unauthorized: {"Missing or invalid credential", "application/json", ErrorResponse}
    ]
  )

  @doc """
  Renders the user or service account, account, credential and permissions the
  request's credential stands for.
  """
  def show(conn, _params) do
    %{current_scope: scope, current_auth: %{credential: credential}} = conn.assigns

    json(conn, %{
      data: %{
        principal_kind: if(scope.service_account, do: "service_account", else: "user"),
        user: user_json(scope.user),
        service_account: service_account_json(scope.service_account),
        credential: credential_json(credential),
        account: %{
          id: scope.account.id,
          name: scope.account.name,
          slug: scope.account.slug,
          time_zone: scope.account.time_zone
        },
        owner: scope.owner?,
        permissions: Enum.sort(scope.permissions)
      }
    })
  end

  defp user_json(nil), do: nil
  defp user_json(user), do: %{id: user.id, email: user.email, time_zone: user.time_zone}

  defp service_account_json(nil), do: nil
  defp service_account_json(service), do: %{id: service.id, name: service.name}

  defp credential_json(credential) do
    credential
    |> Map.take([:kind, :id, :name, :scopes, :expires_at])
    |> Map.put(:grant_id, if(credential.kind == :human_oauth, do: credential.id))
  end
end
