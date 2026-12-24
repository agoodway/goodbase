defmodule GoodBase.Support.LifecycleTest do
  use GoodBase.SupportWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  import GoodBase.AccountsFixtures
  import GoodBase.SupportFixtures
  import GoodBase.TestEnv

  alias GoodBase.Accounts.Scope
  alias GoodBase.Hooks
  alias GoodBase.Hooks.Handler
  alias GoodBase.Repo
  alias GoodBase.Support

  alias GoodBase.Support.{
    ResponderContext,
    ResponderRunner,
    TestResponder,
    TestResponderContext,
    VisitorToken
  }

  @ticket %{subject: "Cannot sign in", description: "My login link expired"}

  defmodule Provider do
    @behaviour Hooks.Provider
    @behaviour Hooks.Callback
    @behaviour Hooks.Observer
    @behaviour Support.VisitorContext

    @impl true
    def handlers do
      [
        event("support.chat.started"),
        event("support.ticket.created"),
        prompt("account", "second", 20),
        prompt("account", "first", 10),
        prompt("installation", "general", 10)
      ]
    end

    defp event(key) do
      %Handler{
        key: key,
        id: "observe",
        kind: :emit,
        version: 1,
        mode: :durable,
        callback: __MODULE__
      }
    end

    defp prompt(scope, id, priority) do
      %Handler{
        key: "support.responder.#{scope}.prompt",
        id: id,
        kind: :contribute,
        version: 1,
        priority: priority,
        callback: __MODULE__
      }
    end

    @impl true
    def handle(_, _), do: :ok

    @impl true
    def call(invocation, data) do
      send(self(), {:prompt, invocation.context.account_id, data})
      {:ok, [%{"text" => invocation.handler_id}]}
    end

    @impl true
    def fetch(_), do: :skip

    @impl true
    def track(name, data, _) do
      send(self(), {:tracked, name, data})
      :ok
    end
  end

  defmodule Unavailable do
    @behaviour Hooks.Delivery
    @impl true
    def stage(_, _, _), do: {:error, :unavailable}
  end

  setup do
    put_env_on_exit(:goodbase_support, :visitor_context, Provider)
    put_env_on_exit(:goodbase_support, :responder_context_provider, TestResponderContext)
    :ok
  end

  defp install(delivery \\ Hooks.DeliveryAdapter) do
    previous = Hooks.runtime()
    on_exit(fn -> :persistent_term.put(Hooks, previous) end)
    opts = Application.get_env(:goodbase, Hooks, [])

    put_env_on_exit(
      :goodbase,
      Hooks,
      Keyword.merge(opts, providers: [Provider], delivery: {delivery, []})
    )

    Hooks.validate!()
  end

  defp events(account_id) do
    Repo.query!(
      """
      SELECT input->'event'->>'key', input->'event'->'data'
      FROM pgflow.runs
      WHERE flow_slug = 'hooks_deliver' AND input->'context'->>'account_id' = $1
      """,
      [account_id]
    ).rows
  end

  test "account milestones enqueue only IDs once, including admin, chat and dashboard tickets" do
    install()
    %{account: account, scope: scope} = scoped_member_fixture()
    admin = Scope.for_user(superadmin_fixture())
    assert {:ok, session} = Support.get_or_create_session(scope)
    assert {:ok, %{id: id}} = Support.get_or_create_session(scope)
    assert id == session.id
    assert {:ok, dashboard} = Support.create_ticket_from_dashboard(scope, @ticket)
    assert {:ok, chat, _} = Support.create_ticket_from_chat({:customer, scope}, id, @ticket)

    assert {:ok, standalone} =
             Support.create_ticket_from_admin(
               admin,
               Map.merge(@ticket, %{account_id: account.id, requester_email: scope.user.email})
             )

    expected =
      for ticket <- [dashboard, chat, standalone],
          do: ["support.ticket.created", %{"ticket_id" => ticket.id}]

    assert Enum.sort(events(account.id)) ==
             Enum.sort([["support.chat.started", %{"session_id" => id}] | expected])

    refute_received {:tracked, _, _}
  end

  test "responder commits a single event with its ticket" do
    install()
    %{account: account, user: user} = scoped_member_fixture()
    put_env_on_exit(:goodbase_support, :bot_enabled, true)
    put_env_on_exit(:goodbase_support, :bot_feature_flag, nil)

    put_env_on_exit(:goodbase_support, :responder,
      module: TestResponder,
      handler: fn _, _ -> {:ok, {:create_ticket, @ticket, "Ticket opened", %{}}} end
    )

    session =
      session_fixture(%{
        account_id: account.id,
        user_id: user.id,
        visitor_token_hash: nil,
        responder_mode: :bot
      })

    trigger = message_fixture(session)
    assert {:ok, :create_ticket} = ResponderRunner.run_sync(session.id, trigger.id)
    [ticket] = Support.list_session_tickets(session.id)
    assert events(account.id) == [["support.ticket.created", %{"ticket_id" => ticket.id}]]
    refute_received {:tracked, _, _}
  end

  test "dashboard keeps the submitted ticket when delivery is unavailable", %{conn: conn} do
    enable_support_web_hooks()
    install(Unavailable)
    %{account: account, user: member, scope: member_scope} = scoped_member_fixture(:member)
    conn = log_in_user(conn, member)
    {:ok, view, _} = live(conn, "/dashboard/accounts/#{account.slug}/support")
    view |> element("#dashboard-new-ticket-button") |> render_click()

    html =
      view
      |> form("#dashboard-new-ticket-form", ticket: @ticket)
      |> render_submit()

    assert html =~ "Could not create the support ticket"
    assert has_element?(view, "#dashboard-new-ticket-form input[value='Cannot sign in']")
    assert has_element?(view, "#dashboard-new-ticket-form textarea", @ticket.description)
    assert {:ok, []} = Support.list_customer_tickets(member_scope)
  end

  test "a staging error rolls back both account and chat writes" do
    install(Unavailable)
    %{account: account, scope: scope} = scoped_member_fixture()
    assert {:error, :support_event_failed} = Support.get_or_create_session(scope)
    assert Support.list_customer_sessions(scope) == []

    session =
      session_fixture(%{account_id: account.id, user_id: scope.user.id, visitor_token_hash: nil})

    assert {:error, :support_event_failed} =
             Support.create_ticket_from_chat(:bot, session.id, @ticket)

    assert Support.list_public_messages(session.id) == []
    assert Support.list_session_tickets(session.id) == []
    assert {:ok, []} = Support.list_customer_tickets(scope)
    refute_received {:tracked, _, _}
  end

  test "visitor tracking remains available for unscoped chat and tickets" do
    install()
    caller = %{visitor_token: VisitorToken.generate(), ip: "198.51.100.210"}
    {:ok, %{id: session_id}} = Support.get_or_create_session(caller)
    assert_received {:tracked, "support_chat_started", %{"session_id" => ^session_id}}
    attrs = Map.put(@ticket, :requester_email, "visitor@example.org")

    {:ok, %{id: ticket_id}, _} =
      Support.create_ticket_from_chat({:customer, caller}, session_id, attrs)

    assert_received {:tracked, "support_ticket_created", %{"ticket_id" => ^ticket_id}}
    refute_received {:tracked, _, _}
  end

  test "without handlers an account keeps the original visitor and prompt callbacks" do
    %{account: account, scope: scope} = scoped_member_fixture()
    {:ok, session} = Support.get_or_create_session(scope)
    assert_received {:tracked, "support_chat_started", _}

    assert ResponderContext.system_prompt_addendum(session, scope.user, account) ==
             "Product name is AcmeCloud."
  end

  test "prompt contributions use the session scope and replace the legacy addendum in priority order" do
    install()
    %{account: account, user: user} = scoped_member_fixture()

    session =
      session_fixture(%{account_id: account.id, user_id: user.id, visitor_token_hash: nil})

    assert ResponderContext.system_prompt_addendum(session, user, account) == "first\n\nsecond"
    assert_received {:prompt, account_id, data}
    assert account_id == account.id
    assert data == %{"session_id" => session.id}
    assert ResponderContext.system_prompt_addendum(session_fixture(), nil, nil) == "general"
    assert_received {:prompt, nil, _}
  end
end
