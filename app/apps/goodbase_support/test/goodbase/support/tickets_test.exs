defmodule GoodBase.Support.TicketsTest do
  use GoodBase.Support.DataCase, async: true

  import GoodBase.AccountsFixtures
  import GoodBase.SupportFixtures

  alias GoodBase.Accounts.Scope
  alias GoodBase.Authorization
  alias GoodBase.Support
  alias GoodBase.Support.{PubSub, VisitorToken}

  describe "ticket creation from admin and chat" do
    test "superadmin creates standalone ticket; non-superadmin is unauthorized" do
      admin_scope = Scope.for_user(superadmin_fixture())
      regular_scope = Scope.for_user(user_fixture())
      %{account: account, user: member} = scoped_member_fixture(:member)

      assert {:error, :unauthorized} ==
               Support.create_ticket_from_admin(regular_scope, %{
                 subject: "Nope",
                 description: "Nope",
                 requester_email: "a@example.com"
               })

      {:ok, ticket} =
        Support.create_ticket_from_admin(admin_scope, %{
          subject: "Export timeout",
          description: "CSV export hangs above 10k rows",
          priority: :high,
          account_id: account.id,
          requester_user_id: member.id
        })

      assert ticket.source == :admin
      assert ticket.session_id == nil
      assert ticket.requester_email == member.email
      assert ticket.priority == :high
    end

    test "creating a ticket from an anonymous chat requires an email and posts a system card" do
      caller = %{visitor_token: VisitorToken.generate(), ip: "198.51.100.9"}
      {:ok, session} = Support.get_or_create_session(caller)

      assert {:error, :email_required} ==
               Support.create_ticket_from_chat({:customer, caller}, session.id, %{
                 subject: "Login broken",
                 description: "Cannot sign in"
               })

      {:ok, session} =
        Support.capture_visitor_email(caller, session.id, %{email: "anon@example.com"})

      {:ok, ticket, sys_msg} =
        Support.create_ticket_from_chat({:customer, caller}, session.id, %{
          subject: "Login broken",
          description: "Cannot sign in"
        })

      assert ticket.source == :chat_customer
      assert ticket.session_id == session.id
      assert ticket.requester_email == "anon@example.com"
      assert sys_msg.sender_type == :system
      assert sys_msg.metadata["event"] == "ticket_created"
      assert sys_msg.metadata["ticket_id"] == ticket.id

      # Multiple tickets can be linked to one session (e.g. second one created by admin)
      admin_scope = Scope.for_user(superadmin_fixture())

      {:ok, ticket2, _} =
        Support.create_ticket_from_chat({:admin, admin_scope}, session.id, %{
          subject: "Follow-up billing check",
          description: "Also check invoice #42"
        })

      assert ticket2.source == :chat_admin
      assert length(Support.list_session_tickets(session.id)) == 2
    end
  end

  describe "account permission boundaries and internal note isolation" do
    test "support:view sees own tickets only; support:manage sees all account tickets and never another account's" do
      %{account: account, user: admin_user, scope: account_admin_scope} =
        scoped_member_fixture(:admin)

      member_a = user_fixture()
      account_user_fixture(member_a, account, :member)
      {:ok, scope_a} = Authorization.load_scope(Scope.for_user(member_a), account)

      member_b = user_fixture()
      account_user_fixture(member_b, account, :member)
      {:ok, scope_b} = Authorization.load_scope(Scope.for_user(member_b), account)

      %{scope: other_account_scope} = scoped_member_fixture(:admin)

      {:ok, ticket_a} =
        Support.create_ticket_from_dashboard(scope_a, %{
          subject: "Member A issue",
          description: "Details A"
        })

      {:ok, ticket_b} =
        Support.create_ticket_from_dashboard(scope_b, %{
          subject: "Member B issue",
          description: "Details B"
        })

      {:ok, list_a} = Support.list_customer_tickets(scope_a)
      assert Enum.map(list_a, & &1.id) == [ticket_a.id]
      assert {:error, :not_found} == Support.get_customer_ticket(scope_a, ticket_b.id)

      {:ok, list_admin} = Support.list_customer_tickets(account_admin_scope)
      assert MapSet.new(list_admin, & &1.id) == MapSet.new([ticket_a.id, ticket_b.id])
      assert {:ok, _} = Support.get_customer_ticket(account_admin_scope, ticket_a.id)
      assert admin_user.id != member_a.id

      {:ok, other_list} = Support.list_customer_tickets(other_account_scope)
      assert other_list == []
      assert {:error, :not_found} == Support.get_customer_ticket(other_account_scope, ticket_a.id)
    end

    test "internal ticket notes stay hidden from customers and status updates record timeline entries" do
      superadmin = superadmin_fixture()
      admin_scope = Scope.for_user(superadmin)
      %{scope: member_scope} = scoped_member_fixture(:member)

      {:ok, ticket} =
        Support.create_ticket_from_dashboard(member_scope, %{
          subject: "Webhook retries",
          description: "Seeing 500s"
        })

      PubSub.subscribe(PubSub.ticket_topic(ticket.id))

      {:ok, internal_note, _} =
        Support.reply_to_ticket_as_admin(admin_scope, ticket.id, %{body: "Check Sentry"},
          visibility: :internal
        )

      assert internal_note.visibility == :internal
      assert Support.list_public_ticket_entries(ticket.id) == []
      refute_receive {:ticket_entry_created, _}

      {:ok, public_reply, _} =
        Support.reply_to_ticket_as_admin(admin_scope, ticket.id, %{body: "Investigating now"},
          visibility: :public
        )

      assert_receive {:ticket_entry_created, %{id: reply_id}}
      assert reply_id == public_reply.id

      {:ok, updated, change_entries} =
        Support.update_ticket(admin_scope, ticket.id, %{
          status: :resolved,
          priority: :urgent,
          assigned_admin_id: superadmin.id
        })

      assert updated.status == :resolved
      assert updated.resolved_at != nil

      assert Enum.map(change_entries, & &1.kind) == [
               :status_change,
               :priority_change,
               :assignment_change
             ]

      # Only public entries (public reply + status_change) are visible to customer
      public_ids = Enum.map(Support.list_public_ticket_entries(ticket.id), & &1.kind)
      assert public_ids == [:comment, :status_change]

      # Customer reply reopens a resolved ticket
      {:ok, customer_reply, reopened} =
        Support.reply_to_ticket_as_customer(member_scope, ticket.id, %{body: "Still happening"})

      assert customer_reply.author_type == :customer
      assert reopened.status == :open

      # Filtering works in admin list
      {:ok, filtered} =
        Support.list_admin_tickets(admin_scope,
          priority: :urgent,
          assigned_admin_id: superadmin.id,
          search: "SUP-#{ticket.number}"
        )

      assert Enum.map(filtered, & &1.id) == [ticket.id]
    end

    test "member with support:manage sees own merged pre-login tickets without seeing others'" do
      %{user: owner, scope: owner_scope} = scoped_member_fixture(:owner)
      stranger = user_fixture()

      own_merged =
        ticket_fixture(%{
          account_id: nil,
          requester_user_id: owner.id,
          requester_email: owner.email,
          subject: "Owner pre-login ticket"
        })

      stranger_merged =
        ticket_fixture(%{
          account_id: nil,
          requester_user_id: stranger.id,
          requester_email: stranger.email,
          subject: "Stranger pre-login ticket"
        })

      {:ok, listed} = Support.list_customer_tickets(owner_scope)
      assert own_merged.id in Enum.map(listed, & &1.id)
      refute stranger_merged.id in Enum.map(listed, & &1.id)

      assert {:ok, fetched} = Support.get_customer_ticket(owner_scope, own_merged.id)
      assert fetched.id == own_merged.id
      assert {:error, :not_found} = Support.get_customer_ticket(owner_scope, stranger_merged.id)
    end

    test "ticket retains its own context snapshot even if the linked chat moves on or role changes later" do
      %{account: account, user: member, scope: member_scope} = scoped_member_fixture(:member)
      %{scope: owner_scope} = scoped_member_fixture(:owner)
      _ = owner_scope

      {:ok, session} =
        Support.get_or_create_session(member_scope,
          start_path: "/dashboard/accounts/#{account.slug}/users",
          start_page_title: "Users · GoodBase",
          user_agent:
            "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 Chrome/131.0.0.0 Safari/537.36 Edg/131.0.0.0",
          diagnostic_id: "req-chat-1"
        )

      {:ok, ticket, _sys_msg} =
        Support.create_ticket_from_chat({:customer, member_scope}, session.id, %{
          subject: "Billing button disabled",
          description: "Cannot click upgrade",
          page_path: "/dashboard/accounts/#{account.slug}/billing?secret=1",
          page_title: "Billing settings · GoodBase",
          diagnostic_id: "req-ticket-2"
        })

      assert ticket.reported_context["submission_source"] == "widget"
      assert ticket.reported_context["page_path"] == "/dashboard/accounts/:account_slug/billing"
      assert ticket.reported_context["page_label"] == "Billing settings"

      assert ticket.reported_context["chat_start_path"] ==
               "/dashboard/accounts/:account_slug/users"

      assert ticket.reported_context["account_roles"] == ["Member"]
      assert ticket.reported_context["browser"] == "Edge"
      assert ticket.reported_context["os"] == "Windows"
      assert ticket.reported_context["diagnostic_id"] == "req-ticket-2"

      # Chat later moves to another page and member's role changes to Admin
      {:ok, _msg, moved_session} =
        Support.send_customer_message(member_scope, session.id, %{
          body: "Moved over to service accounts",
          page_path: "/dashboard/accounts/#{account.slug}/service-accounts",
          page_title: "Service accounts · GoodBase"
        })

      assert moved_session.visitor_context["latest_path"] ==
               "/dashboard/accounts/:account_slug/service-accounts"

      admin_role =
        GoodBase.Repo.get_by!(GoodBase.Authorization.Role,
          account_id: account.id,
          template_key: "admin"
        )

      account_user =
        GoodBase.Repo.get_by!(GoodBase.Accounts.AccountUser,
          account_id: account.id,
          user_id: member.id
        )

      GoodBase.Repo.delete_all(
        from(aur in GoodBase.Authorization.AccountUserRole,
          where: aur.account_user_id == ^account_user.id
        )
      )

      GoodBase.Repo.insert!(%GoodBase.Authorization.AccountUserRole{
        account_id: account.id,
        account_user_id: account_user.id,
        role_id: admin_role.id
      })

      reloaded_ticket = GoodBase.Repo.get!(GoodBase.Support.Ticket, ticket.id)

      assert reloaded_ticket.reported_context["page_path"] ==
               "/dashboard/accounts/:account_slug/billing"

      assert reloaded_ticket.reported_context["account_roles"] == ["Member"]
    end
  end
end
