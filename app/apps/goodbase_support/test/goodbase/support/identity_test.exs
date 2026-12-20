defmodule GoodBase.Support.IdentityTest do
  use GoodBase.SupportWeb.ConnCase, async: false

  import GoodBase.AccountsFixtures
  import GoodBase.SupportFixtures

  alias GoodBase.Accounts.User
  alias GoodBase.Repo
  alias GoodBase.Support.{Identity, Session, Ticket, VisitorToken}
  alias GoodBaseWeb.UserAuth

  test "logging in merges matching visitor sessions, session tickets, and confirmed-email tickets" do
    token = VisitorToken.generate()
    token_hash = VisitorToken.hash(token)

    user = user_fixture() |> confirmed_user()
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

    assert Repo.get!(Session, anon_session.id).user_id == user.id
    assert Repo.get!(Session, other_session.id).user_id == other_user.id
    assert Repo.get!(Ticket, session_ticket.id).requester_user_id == user.id
    assert Repo.get!(Ticket, email_ticket.id).requester_user_id == user.id
  end

  test "does not merge anonymous tickets by email when the user email is unconfirmed" do
    user = unconfirmed_user_fixture()
    assert is_nil(user.confirmed_at)

    ticket =
      ticket_fixture(%{
        source: :admin,
        requester_user_id: nil,
        requester_email: user.email
      })

    assert {:ok, 0} == Identity.merge_confirmed_email_tickets(user)
    assert Repo.get!(Ticket, ticket.id).requester_user_id == nil
  end

  defp confirmed_user(user) do
    user
    |> User.confirm_changeset()
    |> Repo.update!()
  end
end
