defmodule GoodBase.SupportFixtures do
  @moduledoc """
  Test fixtures for `apps/goodbase_support`.
  """
  alias GoodBase.Accounts.{AccountUser, Scope}
  alias GoodBase.AccountsFixtures
  alias GoodBase.Authorization
  alias GoodBase.Repo
  alias GoodBase.Support.{Message, Session, Ticket}

  @doc "Creates a user with an account membership and loads their scoped permissions."
  @spec scoped_member_fixture(atom()) :: %{
          account: GoodBase.Accounts.Account.t(),
          user: GoodBase.Accounts.User.t(),
          account_user: AccountUser.t(),
          scope: Scope.t()
        }
  def scoped_member_fixture(role \\ :member) do
    account = AccountsFixtures.account_fixture()
    user = AccountsFixtures.user_fixture()
    account_user = AccountsFixtures.account_user_fixture(user, account, role)

    {:ok, scope} =
      user
      |> Scope.for_user()
      |> Authorization.load_scope(account)

    %{account: account, user: user, account_user: account_user, scope: scope}
  end

  @doc "Creates a support session directly in the database."
  @spec session_fixture(map()) :: Session.t()
  def session_fixture(attrs \\ %{}) do
    defaults = %{
      visitor_token_hash: :crypto.hash(:sha256, "tok-#{System.unique_integer([:positive])}"),
      visitor_name: "Visitor #1001",
      status: :open,
      responder_mode: :human,
      last_message_at: DateTime.utc_now()
    }

    %Session{}
    |> Session.create_changeset(Map.merge(defaults, attrs))
    |> Repo.insert!()
  end

  @doc "Creates a support message directly in the database."
  @spec message_fixture(Session.t(), map()) :: Message.t()
  def message_fixture(%Session{} = session, attrs \\ %{}) do
    defaults = %{
      session_id: session.id,
      sender_type: :customer,
      visibility: :public,
      body: "Hello from test #{System.unique_integer([:positive])}"
    }

    %Message{}
    |> Message.create_changeset(Map.merge(defaults, attrs))
    |> Repo.insert!()
  end

  @doc "Creates a support ticket directly in the database."
  @spec ticket_fixture(map()) :: Ticket.t()
  def ticket_fixture(attrs \\ %{}) do
    defaults = %{
      subject: "Test ticket #{System.unique_integer([:positive])}",
      description: "Details about the issue.",
      status: :open,
      priority: :normal,
      source: :admin,
      requester_email: "requester-#{System.unique_integer([:positive])}@example.com"
    }

    %Ticket{}
    |> Ticket.create_changeset(Map.merge(defaults, attrs))
    |> Repo.insert!()
  end
end
