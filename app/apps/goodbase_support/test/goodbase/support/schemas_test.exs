defmodule GoodBase.Support.SchemasTest do
  use GoodBase.Support.DataCase, async: true

  import GoodBase.AccountsFixtures
  import GoodBase.SupportFixtures

  alias GoodBase.Release
  alias GoodBase.Support.{Message, Permissions, Session, Ticket, TicketEntry}

  test "GoodBase.Release.migration_paths/1 discovers goodbase_support migrations" do
    paths = Release.migration_paths(GoodBase.Repo)
    expected = Path.join(:code.priv_dir(:goodbase_support), "repo/migrations")
    assert expected in paths
  end

  test "Permissions reserves paid replies for explicit service grants" do
    assert Permissions.key() == "support"
    assert Permissions.name() == "Support"

    perms = Map.new(Permissions.permissions(), &{&1.name, &1.default_roles})

    assert perms == %{
             "support:view" => [:admin, :member],
             "support:create" => [:admin, :member],
             "support:paid_reply" => [],
             "support:manage" => [:admin]
           }
  end

  describe "Session constraints and optimistic locking" do
    test "rejects a session with neither user_id nor visitor_token_hash" do
      {:error, changeset} =
        %Session{}
        |> Session.create_changeset(%{status: :open, responder_mode: :human})
        |> Repo.insert()

      assert "session must have a user or visitor token" in errors_on(changeset).user_id
    end

    test "rejects a closed session without closed_at" do
      {:error, changeset} =
        %Session{}
        |> Session.create_changeset(%{
          visitor_token_hash: :crypto.hash(:sha256, "closed-without-ts"),
          status: :closed,
          responder_mode: :human
        })
        |> Repo.insert()

      assert "closed_at must be set if and only if status is closed" in errors_on(changeset).status
    end

    test "closes, reopens, and rejects stale status_version updates" do
      session = session_fixture()

      {:ok, closed} =
        session
        |> Session.transition_changeset(%{status: :closed})
        |> Repo.update()

      assert closed.status == :closed
      assert closed.closed_at != nil
      assert closed.status_version == 2

      assert_raise Ecto.StaleEntryError, fn ->
        session
        |> Session.transition_changeset(%{responder_mode: :bot})
        |> Repo.update()
      end

      {:ok, reopened} =
        closed
        |> Session.transition_changeset(%{status: :open})
        |> Repo.update()

      assert reopened.status == :open
      assert reopened.closed_at == nil
      assert reopened.status_version == 3
    end
  end

  describe "Message constraints" do
    test "rejects internal customer messages and bot messages with a sender_user_id" do
      session = session_fixture()
      user = user_fixture()

      {:error, c1} =
        %Message{}
        |> Message.create_changeset(%{
          session_id: session.id,
          sender_type: :customer,
          visibility: :internal,
          body: "Should fail"
        })
        |> Repo.insert()

      assert "customer messages must be public" in errors_on(c1).visibility

      {:error, c2} =
        %Message{}
        |> Message.create_changeset(%{
          session_id: session.id,
          sender_type: :bot,
          sender_user_id: user.id,
          visibility: :public,
          body: "Should fail"
        })
        |> Repo.insert()

      assert "bot and system messages cannot reference a user" in errors_on(c2).sender_user_id
    end
  end

  describe "Ticket and TicketEntry constraints" do
    test "auto-generates sequential ticket number and formats SUP-N" do
      t1 = ticket_fixture()
      t2 = ticket_fixture()

      assert is_integer(t1.number)
      assert t2.number > t1.number
      assert Ticket.formatted_number(t1) == "SUP-#{t1.number}"
    end

    test "rejects ticket with neither requester_user_id nor requester_email" do
      {:error, changeset} =
        %Ticket{}
        |> Ticket.create_changeset(%{
          subject: "Orphan",
          description: "No requester",
          status: :open,
          priority: :normal,
          source: :admin
        })
        |> Repo.insert()

      assert "ticket must have a requester user or email" in errors_on(changeset).requester_email
    end

    test "enforces optimistic locking on Ticket.transition_changeset/2" do
      ticket = ticket_fixture()

      {:ok, updated} =
        ticket
        |> Ticket.transition_changeset(%{status: :resolved})
        |> Repo.update()

      assert updated.resolved_at != nil
      assert updated.status_version == 2

      assert_raise Ecto.StaleEntryError, fn ->
        ticket
        |> Ticket.transition_changeset(%{priority: :urgent})
        |> Repo.update()
      end
    end

    test "rejects blank comment entries and internal customer entries" do
      ticket = ticket_fixture()

      {:error, c1} =
        %TicketEntry{}
        |> TicketEntry.create_changeset(%{
          ticket_id: ticket.id,
          kind: :comment,
          visibility: :public,
          author_type: :admin,
          body: "   "
        })
        |> Repo.insert()

      assert "can't be blank" in errors_on(c1).body

      {:error, c2} =
        %TicketEntry{}
        |> TicketEntry.create_changeset(%{
          ticket_id: ticket.id,
          kind: :comment,
          visibility: :internal,
          author_type: :customer,
          body: "Hidden?"
        })
        |> Repo.insert()

      assert "customer entries must be public" in errors_on(c2).visibility
    end
  end
end
