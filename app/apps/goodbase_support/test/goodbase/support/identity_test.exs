defmodule GoodBase.Support.IdentityTest do
  use GoodBase.SupportWeb.ConnCase, async: false

  import GoodBase.AccountsFixtures
  import GoodBase.SupportFixtures

  alias GoodBase.Accounts.{Scope, User}
  alias GoodBase.Authorization
  alias GoodBase.Repo
  alias GoodBase.Support
  alias GoodBase.Support.{Identity, VisitorToken}
  alias GoodBaseWeb.UserAuth

  test "logging in merges matching visitor sessions, session tickets, and confirmed-email tickets" do
    token = VisitorToken.generate()
    token_hash = VisitorToken.hash(token)

    %{account: account, user: user} = scoped_member_fixture(:member)
    user = confirmed_user(user)
    {:ok, user_scope} = Authorization.load_scope(Scope.for_user(user), account)
    other_user = user_fixture()

    anon_session = session_fixture(%{visitor_token_hash: token_hash, user_id: nil})
    other_session = session_fixture(%{user_id: other_user.id, visitor_token_hash: nil})

    session_ticket =
      ticket_fixture(%{
        source: :chat_customer,
        session_id: anon_session.id,
        requester_user_id: nil,
        requester_email: "different@example.com"
      })

    email_ticket =
      ticket_fixture(%{
        source: :admin,
        requester_user_id: nil,
        requester_email: String.upcase(user.email)
      })

    conn =
      build_conn()
      |> init_test_session(%{})
      |> put_req_cookie(VisitorToken.cookie_name(), VisitorToken.sign(token))

    _conn = UserAuth.log_in_user(conn, user)

    assert {:ok, _} = Support.get_customer_session(Scope.for_user(user), anon_session.id)

    assert {:error, :not_found} =
             Support.get_customer_session(%{visitor_token: token}, anon_session.id)

    assert {:error, :not_found} =
             Support.get_customer_session(Scope.for_user(user), other_session.id)

    assert {:ok, _} = Support.get_customer_session(Scope.for_user(other_user), other_session.id)

    assert {:ok, tickets} = Support.list_customer_tickets(user_scope)
    assert MapSet.new(tickets, & &1.id) == MapSet.new([session_ticket.id, email_ticket.id])
  end

  test "does not merge anonymous tickets by email when the user email is unconfirmed" do
    account = account_fixture()
    user = unconfirmed_user_fixture()
    assert is_nil(user.confirmed_at)
    account_user_fixture(user, account, :member)
    {:ok, scope} = Authorization.load_scope(Scope.for_user(user), account)

    ticket =
      ticket_fixture(%{
        source: :admin,
        requester_user_id: nil,
        requester_email: user.email
      })

    assert {:ok, 0} == Identity.merge_confirmed_email_tickets(user)
    assert {:error, :not_found} == Support.get_customer_ticket(scope, ticket.id)
  end

  defp confirmed_user(user) do
    user
    |> User.confirm_changeset()
    |> Repo.update!()
  end
end
