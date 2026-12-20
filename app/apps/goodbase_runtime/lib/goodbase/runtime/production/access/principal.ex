defmodule GoodBase.Runtime.Production.Access.Principal do
  @moduledoc """
  Revalidates an ApiAuth connection at ingress. Only a member's OAuth access
  token qualifies. Only the projected facts stay in the gate. Neither the
  connection nor credentials belong on recorder nodes.
  """

  alias GoodBase.Accounts.{Account, AccountUser, Scope, User}
  alias GoodBase.{Authorization, Credentials, Oauth}
  alias GoodBase.Authorization.Catalog
  alias GoodBase.Runtime.Production.Access.Permissions
  alias GoodBase.Runtime.Production.TenantGrant
  alias GoodBaseWeb.BearerToken
  alias Plug.Conn

  @doc """
  Checks proof of possession, the complete identity binding and current account grants.

  `:store_unavailable` means the database could not answer, so the caller may
  still be entitled to the read.
  """
  @spec resolve(term()) ::
          {:ok, TenantGrant.principal()} | {:error, :forbidden | :store_unavailable}
  def resolve(%Conn{halted: false, assigns: assigns} = conn) do
    with true <- Permissions in Catalog.features(),
         {:ok, token} <- BearerToken.fetch(conn),
         {:ok, auth} <- authenticate(token),
         true <- bound?(assigns, auth),
         true <- selected?(conn, assigns.current_account) do
      project(auth, assigns)
    else
      {:error, :unavailable} -> {:error, :store_unavailable}
      _ -> {:error, :forbidden}
    end
  rescue
    _ in [DBConnection.ConnectionError, Postgrex.Error] -> {:error, :store_unavailable}
  end

  def resolve(_), do: {:error, :forbidden}

  defp authenticate(token) do
    Credentials.authenticate_bearer(token,
      channel: :api,
      resource: Oauth.api_url(),
      allow_admin_key: false,
      allow_service_account: false,
      touch: false
    )
  end

  defp selected?(conn, %Account{slug: slug}),
    do: Conn.get_req_header(conn, "x-goodbase-account") == [slug]

  # The token presented now must be the one ApiAuth accepted, for the same
  # person, grant and generation.
  defp bound?(
         %{
           current_oauth_token: %{proof: %{} = proof, expires_at: expiry, scopes: ["api:read"]},
           current_service_credential: nil,
           current_admin_api_key: nil,
           current_account_user: %AccountUser{id: member, account_id: account, user_id: user},
           current_account: %Account{id: account, status: :active},
           current_user: %User{id: user},
           current_scope: %Scope{
             account: %Account{id: account},
             user: %User{id: user},
             account_user: %AccountUser{id: member, account_id: account, user_id: user},
             impersonator: nil,
             service_account: nil,
             service_credential: nil,
             execution: nil,
             admin_api_key: nil
           }
         },
         %{
           kind: :human_oauth,
           scopes: ["api:read"],
           scope: %Scope{user: %User{id: user, confirmed_at: %NaiveDateTime{}}},
           oauth_info: %{proof: proof, expires_at: %DateTime{} = expiry}
         }
       ),
       do: true

  defp bound?(_, _), do: false

  defp project(auth, %{current_account: account, current_account_user: %{id: member}}) do
    %{proof: proof, expires_at: expires_at} = auth.oauth_info

    with {:ok, %Scope{account_user: %{id: ^member}} = loaded} <-
           Authorization.load_scope(auth.scope, account),
         scope = Scope.apply_loaders(loaded, :api),
         true <- Authorization.can?(scope, "runtime:inspect") do
      {:ok,
       %{
         kind: :oauth_api_grant,
         account_id: account.id,
         member_id: member,
         grant_id: proof.grant_id,
         grant_generation: proof.generation,
         account_active: true,
         member_active: true,
         confirmed: true,
         status: :active,
         impersonating: false,
         scopes: proof.scopes,
         expires_at: expires_at,
         inspect: true,
         incidents: Authorization.can?(scope, "runtime:incidents")
       }}
    else
      _ -> {:error, :forbidden}
    end
  end
end
