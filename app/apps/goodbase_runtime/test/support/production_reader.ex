defmodule GoodBase.Runtime.ProductionReader do
  @moduledoc """
  An approved superadmin login and the connection it authenticates, for
  production reads. The superadmin need not belong to the account.
  """

  import GoodBase.AccountsFixtures, only: [oauth_access_fixture: 2]
  alias GoodBase.Accounts.{Account, Scope, User}
  alias GoodBase.{Accounts, Repo}
  alias GoodBase.Oauth.GrantLifecycle
  alias GoodBase.Runtime.Production.Storage.Approval
  alias GoodBaseWeb.Plugs.ApiAuth
  alias Plug.Conn

  @doc """
  Makes the user a superadmin, issues a token, approves its login for the
  account and returns `%{token, row, client, grant, conn}`.

  Takes the options of `oauth_access_fixture/2`. The scope defaults to exactly
  `api:read`.
  """
  @spec reader(User.t(), Account.t(), keyword()) :: map()
  def reader(user, account, opts \\ []) do
    {:ok, user} = Accounts.set_superadmin(Repo.get!(User, user.id), true)
    access = oauth_access_fixture(user, Keyword.put_new(opts, :scopes, ["api:read"]))
    approve(access, account)
    Map.put(access, :conn, connect(access.token, account))
  end

  @doc "Approves a login directly, from `at` for `seconds`. Replaces an earlier approval."
  @spec approve(map(), Account.t(), DateTime.t(), pos_integer()) :: Approval.t()
  def approve(%{grant: grant}, account, at \\ DateTime.utc_now(), seconds \\ 3_600) do
    at = DateTime.truncate(at, :second)

    Repo.insert!(
      %Approval{
        grant_id: grant.id,
        account_id: account.id,
        approved_by: grant.user_id,
        approved_at: at,
        expires_at: DateTime.add(at, seconds)
      },
      on_conflict: :replace_all,
      conflict_target: [:grant_id, :account_id]
    )
  end

  @doc "The connection as ApiAuth and the account selection of ApiAccess leave it."
  @spec connect(String.t(), Account.t(), Conn.t()) :: Conn.t()
  def connect(token, account, conn \\ Plug.Test.conn(:get, "/")) do
    conn =
      conn
      |> Conn.put_req_header("authorization", "Bearer " <> token)
      |> Conn.put_req_header("x-goodbase-account", account.slug)
      |> ApiAuth.call(:require_api_auth)

    false = conn.halted
    Conn.assign(conn, :current_account, account)
  end

  @doc "Disconnects the reader's OAuth client, as a person does in their settings."
  @spec revoke(map()) :: :ok
  def revoke(%{grant: grant}) do
    {:ok, :ok} =
      GrantLifecycle.reduce(
        Scope.for_user(Repo.get!(User, grant.user_id)),
        grant.client_id,
        []
      )

    :ok
  end

  @doc "Moves the grant to its next generation, leaving earlier tokens behind."
  @spec advance(map()) :: :ok
  def advance(%{grant: grant}) do
    Repo.update!(Ecto.Changeset.change(grant, generation: grant.generation + 1))
    :ok
  end
end
