defmodule GoodBase.Support.ResponderRunnerTest do
  use GoodBase.Support.DataCase, async: false

  import GoodBase.AccountsFixtures
  import GoodBase.SupportFixtures
  import Swoosh.TestAssertions

  alias GoodBase.Accounts.Scope
  alias GoodBase.Support
  alias GoodBase.Support.{PubSub, ResponderRunner, Session, TestResponder}

  setup do
    keys = [
      :bot_enabled,
      :allow_anonymous_bot,
      :max_anonymous_bot_turns,
      :bot_feature_flag,
      :on_responder_error,
      :admin_alert_email,
      :responder
    ]

    restore = Enum.map(keys, &{&1, Application.fetch_env(:goodbase_support, &1)})

    on_exit(fn ->
      for {k, prev} <- restore do
        case prev do
          {:ok, val} -> Application.put_env(:goodbase_support, k, val)
          :error -> Application.delete_env(:goodbase_support, k)
        end
      end
    end)

    Application.put_env(:goodbase_support, :bot_enabled, true)
    Application.put_env(:goodbase_support, :allow_anonymous_bot, true)
    Application.put_env(:goodbase_support, :max_anonymous_bot_turns, 10)
    Application.put_env(:goodbase_support, :admin_alert_email, "ops@example.com")
    Application.delete_env(:goodbase_support, :bot_feature_flag)
    Application.put_env(:goodbase_support, :on_responder_error, :handoff)

    admin_scope = Scope.for_user(superadmin_fixture())
    flush_emails()

    %{admin_scope: admin_scope}
  end

  test "streams chunks over PubSub and persists one final bot message", %{
    admin_scope: admin_scope
  } do
    Application.put_env(:goodbase_support, :responder,
      module: TestResponder,
      label: "Grok",
      handler: fn _msg, ctx ->
        ctx.on_chunk.("Hello ")
        ctx.on_chunk.("world!")
        {:ok, {:reply, "Hello world!", %{"model" => "grok-test"}}}
      end
    )

    session = session_fixture(%{responder_mode: :bot, status: :waiting_on_support})
    trigger = message_fixture(session, %{sender_type: :customer, body: "Hi"})
    PubSub.subscribe(PubSub.session_topic(session.id))

    assert {:ok, :reply} == ResponderRunner.run_sync(session.id, trigger.id)

    assert_receive {:bot_stream_start, stream_id}
    assert_receive {:bot_stream_chunk, ^stream_id, "Hello "}
    assert_receive {:bot_stream_chunk, ^stream_id, "world!"}
    assert_receive {:bot_stream_end, ^stream_id}

    assert_receive {:message_created,
                    %{sender_type: :bot, body: "Hello world!", sender_label: "Grok"}}

    assert {:ok, updated} = Support.get_admin_session(admin_scope, session.id)
    assert updated.bot_turn_count == 1
    assert updated.status == :waiting_on_customer
  end

  test "discards in-flight bot reply if an admin takes over mid-flight" do
    parent = self()

    Application.put_env(:goodbase_support, :responder,
      module: TestResponder,
      handler: fn _msg, _ctx ->
        send(parent, :bot_started)

        receive do
          :continue -> {:ok, {:reply, "Stale bot reply", %{}}}
        after
          2_000 -> {:error, :test_timeout}
        end
      end
    )

    session = session_fixture(%{responder_mode: :bot, status: :waiting_on_support})
    trigger = message_fixture(session, %{sender_type: :customer, body: "Help!"})
    admin_scope = Scope.for_user(superadmin_fixture())

    task =
      Task.async(fn ->
        ResponderRunner.run_sync(session.id, trigger.id)
      end)

    assert_receive :bot_started
    {:ok, _taken_over} = Support.take_over_session(admin_scope, session.id)
    send(task.pid, :continue)

    assert :discarded_takeover == Task.await(task)

    msgs = Support.list_public_messages(session.id)
    refute Enum.any?(msgs, &(&1.sender_type == :bot))
  end

  test "creates a linked chat_bot ticket and system card on {:create_ticket, ...}" do
    Application.put_env(:goodbase_support, :responder,
      module: TestResponder,
      handler: fn _msg, _ctx ->
        {:ok,
         {:create_ticket,
          %{subject: "Broken webhook", description: "502 on POST", priority: :high},
          "I opened a ticket for our team.", %{}}}
      end
    )

    session =
      session_fixture(%{
        responder_mode: :bot,
        status: :waiting_on_support,
        visitor_email: "guest@example.com"
      })

    trigger = message_fixture(session, %{sender_type: :customer, body: "Open a ticket"})

    assert {:ok, :create_ticket} == ResponderRunner.run_sync(session.id, trigger.id)

    [ticket] = Support.list_session_tickets(session.id)
    assert ticket.source == :chat_bot
    assert ticket.priority == :high
    assert ticket.requester_email == "guest@example.com"

    msgs = Support.list_public_messages(session.id)
    assert Enum.any?(msgs, &(&1.sender_type == :system and &1.metadata["ticket_id"] == ticket.id))
    assert Enum.any?(msgs, &(&1.sender_type == :bot and &1.body =~ "opened a ticket"))
  end

  test "hands off automatically when anonymous bot turn cap is reached", %{
    admin_scope: admin_scope
  } do
    Application.put_env(:goodbase_support, :max_anonymous_bot_turns, 2)
    Application.put_env(:goodbase_support, :responder, module: TestResponder)

    session =
      session_fixture(%{
        responder_mode: :bot,
        status: :waiting_on_support
      })
      |> Session.transition_changeset(%{bot_turn_count: 2})
      |> Repo.update!()

    trigger = message_fixture(session, %{sender_type: :customer, body: "One more question"})

    assert {:ok, :handoff} == ResponderRunner.run_sync(session.id, trigger.id)
    assert {:ok, %{responder_mode: :human}} = Support.get_admin_session(admin_scope, session.id)
    assert_email_sent(to: "ops@example.com")
  end

  test "queues one follow-up pass when a second customer message arrives mid-generation", %{
    admin_scope: admin_scope
  } do
    parent = self()
    counter = :counters.new(1, [])

    Application.put_env(:goodbase_support, :responder,
      module: TestResponder,
      handler: fn _msg, ctx ->
        turn = :counters.get(counter, 1) + 1
        :counters.put(counter, 1, turn)

        if turn == 1 do
          send(parent, :first_turn_started)

          receive do
            :release_first ->
              {:ok, {:reply, "First reply (saw #{length(ctx.messages)} msgs)", %{}}}
          after
            2_000 -> {:error, :test_timeout}
          end
        else
          bodies = Enum.map(ctx.messages, & &1.body)
          send(parent, {:second_turn_saw, bodies})
          {:ok, {:reply, "Follow-up reply", %{}}}
        end
      end
    )

    session = session_fixture(%{responder_mode: :bot, status: :waiting_on_support})
    first_msg = message_fixture(session, %{sender_type: :customer, body: "First question"})

    task =
      Task.async(fn ->
        ResponderRunner.run_sync(session.id, first_msg.id)
      end)

    assert_receive :first_turn_started

    second_msg = message_fixture(session, %{sender_type: :customer, body: "Actually also this"})
    assert :queued_follow_up == ResponderRunner.run_sync(session.id, second_msg.id)

    send(task.pid, :release_first)

    assert_receive {:second_turn_saw, bodies}
    assert "First question" in bodies
    assert "Actually also this" in bodies
    assert {:ok, :reply} == Task.await(task)

    bot_bodies =
      session.id
      |> Support.list_public_messages()
      |> Enum.filter(&(&1.sender_type == :bot))
      |> Enum.map(& &1.body)

    assert bot_bodies == ["First reply (saw 1 msgs)", "Follow-up reply"]
    assert {:ok, %{bot_turn_count: 2}} = Support.get_admin_session(admin_scope, session.id)
  end

  test "hands off gracefully on responder error", %{admin_scope: admin_scope} do
    Application.put_env(:goodbase_support, :responder,
      module: TestResponder,
      handler: fn _msg, _ctx -> {:error, :upstream_503} end
    )

    session = session_fixture(%{responder_mode: :bot, status: :waiting_on_support})
    trigger = message_fixture(session, %{sender_type: :customer, body: "Are you there?"})

    assert {:ok, :handoff} == ResponderRunner.run_sync(session.id, trigger.id)
    assert {:ok, %{responder_mode: :human}} = Support.get_admin_session(admin_scope, session.id)
    assert Support.list_session_tickets(session.id) == []
  end

  defp flush_emails do
    receive do
      {:email, _} -> flush_emails()
    after
      0 -> :ok
    end
  end
end
