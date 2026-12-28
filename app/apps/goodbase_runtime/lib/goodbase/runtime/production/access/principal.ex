defmodule GoodBase.Runtime.Production.Access.Principal do
  @moduledoc """
  Revalidates who is reading at ingress: an approved superadmin login over the
  API, or a superadmin on an admin page. Only the projected facts stay in the
  gate. Neither the connection nor credentials belong on recorder nodes.
  """

  alias GoodBase.Accounts.{Account, Scope, User}
  alias GoodBase.{Credentials, Oauth, Repo}
  alias GoodBase.Oauth.GrantLifecycle
  alias GoodBase.Runtime.Production.Access.Page
  alias GoodBase.Runtime.Production.Storage.Approval
  alias GoodBase.Runtime.Production.TenantGrant
  alias GoodBaseWeb.BearerToken
  alias Plug.Conn

  @page_seconds 60

  @doc """
  Checks who is asking against live rows, on every call.

  A connection needs proof of possession, the complete identity binding and an
  approval of its login for the selected account. A page needs only a user who
  is still a superadmin. `:store_unavailable` means the database could not
  answer, so the caller may still be entitled to the read.
  """
  @spec resolve(term()) ::
          {:ok, TenantGrant.principal()} | {:error, :forbidden | :store_unavailable}
  def resolve(%Conn{halted: false, assigns: assigns} = conn) do
    with {:ok, token} <- BearerToken.fetch(conn),
         {:ok, auth} <- authenticate(token),
         true <- bound?(assigns, auth),
         true <- selected?(conn, assigns.current_account),
         {:ok, _} = ok <-
           approved(
             auth.scope.user,
             auth.oauth_info.proof,
             assigns.current_account.id,
             auth.oauth_info.expires_at
           ) do
      ok
    else
      {:error, :unavailable} -> {:error, :store_unavailable}
      _ -> {:error, :forbidden}
    end
  rescue
    _ in [DBConnection.ConnectionError, Postgrex.Error] -> {:error, :store_unavailable}
  end

  def resolve(%Page{
        scope: %Scope{user: %User{id: id}, admin_api_key: nil} = scope,
        account_id: account,
        opened_at: opened
      }) do
    until = DateTime.add(opened, @page_seconds)

    with true <- Scope.superadmin?(scope),
         %User{superadmin: true, confirmed_at: %NaiveDateTime{}} <- Repo.get(User, id),
         true <- active?(account) do
      {:ok,
       facts(%{
         kind: :superadmin_page,
         account_id: account,
         user_id: id,
         grant_id: nil,
         grant_generation: nil,
         scopes: [],
         expires_at: until,
         window: %{issued_at: opened, until: until}
       })}
    else
      _ -> {:error, :forbidden}
    end
  rescue
    _ in [DBConnection.ConnectionError, Postgrex.Error] -> {:error, :store_unavailable}
  end

  def resolve(_), do: {:error, :forbidden}

  @doc "Facts about a live login, if its owner is a superadmin and it is approved for the account."
  @spec approved(User.t(), map(), binary(), DateTime.t()) ::
          {:ok, TenantGrant.principal()} | :error
  def approved(%User{superadmin: true, id: user}, proof, account, expires_at) do
    with true <- active?(account),
         %{} = window <- Repo.one(Approval.window(proof.grant_id, account)) do
      {:ok,
       facts(%{
         kind: :superadmin_login,
         account_id: account,
         user_id: user,
         grant_id: proof.grant_id,
         grant_generation: proof.generation,
         scopes: proof.scopes,
         expires_at: expires_at,
         window: window
       })}
    else
      _ -> :error
    end
  end

  def approved(_, _, _, _), do: :error

  @doc """
  The owner and proof of a login that still has a live credential. The proof
  requires a confirmed owner, an unrevoked grant and exactly `api:read`.
  """
  @spec login(binary()) :: {:ok, User.t(), map()} | {:error, atom()}
  def login(grant_id) do
    with %GrantLifecycle{scopes: ["api:read"]} = grant <- Repo.get(GrantLifecycle, grant_id),
         proof =
           grant
           |> Map.take([:generation, :user_id, :client_id, :resource, :scopes])
           |> Map.put(:grant_id, grant.id),
         {:ok, user} <- GrantLifecycle.verify(proof, ["api:read"]) do
      {:ok, user, proof}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_credential}
    end
  end

  defp active?(account), do: match?(%Account{status: :active}, Repo.get(Account, account))

  defp facts(facts) do
    Map.merge(facts, %{
      account_active: true,
      confirmed: true,
      superadmin: true,
      status: :active,
      impersonating: false
    })
  end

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
  # person, grant and generation. ApiAccess selects the account without loading
  # it into the scope, so a scope with an account came from somewhere else.
  defp bound?(
         %{
           current_oauth_token: %{proof: %{} = proof, expires_at: expiry, scopes: ["api:read"]},
           current_service_credential: nil,
           current_admin_api_key: nil,
           current_account_user: nil,
           current_account: %Account{status: :active},
           current_user: %User{id: user},
           current_scope: %Scope{
             account: nil,
             user: %User{id: user},
             account_user: nil,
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
end
