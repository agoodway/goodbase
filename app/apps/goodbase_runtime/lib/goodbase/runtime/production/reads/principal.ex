defmodule GoodBase.Runtime.Production.Reads.Principal do
  @moduledoc "Refresh an already authenticated directory binding without forwarding credentials."
  alias GoodBase.Accounts.{AccountUser, Scope}
  alias GoodBase.{Authorization, Repo}
  alias GoodBase.Authorization.Catalog
  alias GoodBase.Oauth.GrantLifecycle
  alias GoodBase.Runtime.Production.Access.Permissions
  alias GoodBase.Runtime.Production.TenantGrant

  @doc """
  Recheck account membership, the OAuth grant and permissions on the selected boot.

  The access token stays at ingress, so its bound expiry is returned unchanged.
  """
  @spec resolve(TenantGrant.reader()) ::
          {:ok, TenantGrant.principal()} | :error | {:error, :store_unavailable}
  def resolve(%{
        grant_id: id,
        grant_generation: generation,
        account_id: account,
        member_id: member,
        token_expires_at: %DateTime{} = expires_at
      }) do
    with true <- Permissions in Catalog.features(),
         %AccountUser{account_id: ^account, locked_at: nil} = row <- Repo.get(AccountUser, member),
         %{user: user, account: %{status: :active} = active} <-
           Repo.preload(row, [:user, :account]),
         {:ok, scopes} <- live_grant(id, generation, user.id),
         {:ok, %{account_user: %{id: ^member}} = loaded} <-
           Authorization.load_scope(Scope.for_user(user), active) do
      scope = Scope.apply_loaders(loaded, :api)

      {:ok,
       %{
         kind: :oauth_api_grant,
         account_id: account,
         member_id: member,
         grant_id: id,
         grant_generation: generation,
         account_active: true,
         member_active: true,
         confirmed: true,
         status: :active,
         impersonating: false,
         scopes: scopes,
         expires_at: expires_at,
         inspect: Authorization.can?(scope, "runtime:inspect"),
         incidents: Authorization.can?(scope, "runtime:incidents")
       }}
    else
      {:error, :unavailable} -> {:error, :store_unavailable}
      _ -> :error
    end
  rescue
    _ in [DBConnection.ConnectionError, Postgrex.Error] -> {:error, :store_unavailable}
  end

  def resolve(_), do: :error

  # verify/2 also requires a confirmed owner, an unrevoked grant, a client that
  # may still hold one and a live credential under this generation.
  defp live_grant(id, generation, user) do
    with %GrantLifecycle{user_id: ^user, generation: ^generation, scopes: ["api:read"]} = grant <-
           Repo.get(GrantLifecycle, id),
         snapshot =
           grant
           |> Map.take([:generation, :user_id, :client_id, :resource, :scopes])
           |> Map.put(:grant_id, grant.id),
         {:ok, _user} <- GrantLifecycle.verify(snapshot, ["api:read"]) do
      {:ok, grant.scopes}
    end
  end
end
