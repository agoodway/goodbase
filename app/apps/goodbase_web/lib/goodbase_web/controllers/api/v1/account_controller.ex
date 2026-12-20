defmodule GoodBaseWeb.Api.V1.AccountController do
  @moduledoc """
  Lists active accounts the authenticated caller may access.
  """
  use GoodBaseWeb, :controller
  use OpenApiSpex.ControllerSpecs
  use GoodBaseWeb.ApiAccess

  alias GoodBase.Accounts
  alias GoodBaseWeb.Schemas.{AccountListResponse, ErrorResponse}

  action_fallback GoodBaseWeb.FallbackController

  tags(["Identity"])

  access(:index, scope: :read, permission: nil, user_scoped: true, service_account: true)

  operation(:index,
    summary: "List your accounts",
    "x-goodbase": %{kind: "query", resource: "accounts", cache: %{persist: true}},
    description:
      "Active accounts the authenticated user belongs to (OAuth 2.1 access tokens), or the one account of the calling service account.",
    responses: [
      ok: {"Accessible accounts", "application/json", AccountListResponse},
      unauthorized: {"Missing or invalid credential", "application/json", ErrorResponse},
      forbidden:
        {"Insufficient scope or disallowed credential", "application/json", ErrorResponse}
    ]
  )

  @doc "Lists active accounts accessible to the authenticated caller."
  def index(conn, _params) do
    accounts =
      if conn.assigns.current_service_credential do
        [account_json(conn.assigns.current_account, false)]
      else
        conn.assigns.current_user
        |> Accounts.list_user_memberships()
        |> Enum.filter(fn au -> is_nil(au.locked_at) and au.account.status == :active end)
        |> Enum.map(fn au ->
          owner? = Enum.any?(au.roles, &(&1.template_key == "owner"))
          account_json(au.account, owner?)
        end)
      end

    json(conn, %{data: accounts})
  end

  defp account_json(account, owner?) do
    %{
      id: account.id,
      name: account.name,
      slug: account.slug,
      time_zone: account.time_zone,
      owner: owner?
    }
  end
end
