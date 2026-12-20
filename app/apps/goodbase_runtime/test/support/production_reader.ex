defmodule GoodBase.Runtime.ProductionReader do
  @moduledoc "A member's OAuth access token and the connection it authenticates, for production reads."

  import GoodBase.AccountsFixtures, only: [oauth_access_fixture: 2]
  alias GoodBase.Accounts.{Account, Scope, User}
  alias GoodBase.{Authorization, Repo}
  alias GoodBase.Oauth.GrantLifecycle
  alias GoodBaseWeb.Plugs.ApiAuth
  alias Plug.Conn

  @doc """
  Issues a token and returns `%{token, row, client, grant, conn}`.

  Takes the options of `oauth_access_fixture/2`. The scope defaults to exactly
  `api:read`.
  """
  @spec reader(User.t(), Account.t(), keyword()) :: map()
  def reader(user, account, opts \\ []) do
    access = oauth_access_fixture(user, Keyword.put_new(opts, :scopes, ["api:read"]))
    Map.put(access, :conn, connect(access.token, user, account))
  end

  @doc "The connection as ApiAuth and the account selection of ApiAccess leave it."
  @spec connect(String.t(), User.t(), Account.t(), Conn.t()) :: Conn.t()
  def connect(token, user, account, conn \\ Plug.Test.conn(:get, "/")) do
    conn =
      conn
      |> Conn.put_req_header("authorization", "Bearer " <> token)
      |> Conn.put_req_header("x-goodbase-account", account.slug)
      |> ApiAuth.call(:require_api_auth)

    false = conn.halted
    {:ok, scope} = Authorization.load_scope(Scope.for_user(user), account)

    conn
    |> Conn.assign(:current_account, account)
    |> Conn.assign(:current_account_user, scope.account_user)
    |> Conn.assign(:current_scope, scope)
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
