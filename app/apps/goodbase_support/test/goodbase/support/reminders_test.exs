defmodule GoodBase.Support.RemindersTest do
  use GoodBase.Support.DataCase, async: false

  import GoodBase.AccountsFixtures
  import GoodBase.SupportFixtures
  import Swoosh.TestAssertions

  alias GoodBase.Accounts.Scope
  alias GoodBase.Support
  alias GoodBase.Support.{Message, Session, UnansweredReminder}
  alias GoodBase.Support.Reminders.{Deliver, Pending, Sweep, SweepJob}
  alias GoodBase.{TestEnv, Workloads}

  setup do
    prev_alert = Application.fetch_env(:goodbase_support, :admin_alert_email)
    prev_mins = Application.fetch_env(:goodbase_support, :unanswered_reminder_minutes)

    on_exit(fn ->
      restore(:admin_alert_email, prev_alert)
      restore(:unanswered_reminder_minutes, prev_mins)
    end)

    Application.put_env(:goodbase_support, :admin_alert_email, "ops@example.com")
    Application.put_env(:goodbase_support, :unanswered_reminder_minutes, 10)
    :ok
  end

  defp restore(key, {:ok, val}), do: Application.put_env(:goodbase_support, key, val)
  defp restore(key, :error), do: Application.delete_env(:goodbase_support, key)

  test "producers queue reminders and only Support consumers sweep and deliver them" do
    TestEnv.put_env_on_exit(:goodbase, :workload_selector, "goodbase_support")
    TestEnv.put_env_on_exit(:goodbase, :selected_workloads, MapSet.new())
    Workloads.configure!()
    assert Support.Application.reminder_workers() == []

    TestEnv.put_env_on_exit(:goodbase, PgFlow,
      repo: Repo,
      min_poll_interval: 50,
      max_poll_interval: 100
    )

    TestEnv.put_env_on_exit(:pgflow, :repo, Repo)

    for selector <- ["goodbase:pgflow", "none"] do
      Application.put_env(:goodbase, :workload_selector, selector)
      Workloads.configure!()
      assert Support.Application.reminder_workers() == []
    end

    assert GoodBase.PgFlow.children() == []
    old = DateTime.add(DateTime.utc_now(), -15, :minute)
    first = session_fixture(%{responder_mode: :human, status: :waiting_on_support})
    insert_backdated_customer_msg(first, old)
    assert {:ok, %{queued: [%{id: id, state: :queued}]}} = Sweep.run()

    assert Repo.exists?(
             from r in PgFlow.Schema.Run,
               where: r.flow_slug == "support_reminder_deliver" and r.input["reminder_id"] == ^id
           )

    second = session_fixture(%{responder_mode: :human, status: :waiting_on_support})
    insert_backdated_customer_msg(second, old)
    assert {:ok, sweep_id} = PgFlow.enqueue(SweepJob, %{})

    for selector <- [nil, "all", "goodbase_support"] do
      Application.put_env(:goodbase, :workload_selector, selector)
      Workloads.configure!()
      assert [_] = Support.Application.reminder_workers()
    end

    Application.put_env(:goodbase, :workload_selector, "goodbase_support:reminders")
    Workloads.configure!()

    event = [:pgflow, :run, :completed]
    ref = :telemetry_test.attach_event_handlers(self(), [event])
    on_exit(fn -> :telemetry.detach(ref) end)
    [executor] = GoodBase.PgFlow.children()
    start_supervised!(executor)
    [starter] = Support.Application.reminder_workers()
    start_supervised!(starter)

    assert_receive {^event, ^ref, _, %{flow_slug: "support_reminder_sweep", run_id: ^sweep_id}},
                   5000

    for _ <- 1..2 do
      assert_receive {^event, ^ref, _, %{flow_slug: "support_reminder_deliver"}}, 5000
    end

    assert Repo.get!(UnansweredReminder, id).state == :sent
    assert Repo.get_by!(UnansweredReminder, session_id: second.id).state == :sent
  end

  test "sweeps due human sessions, delivers once, and cancels if answered before delivery" do
    now = DateTime.utc_now()
    old = DateTime.add(now, -15 * 60, :second)

    human_due = session_fixture(%{responder_mode: :human, status: :waiting_on_support})
    bot_session = session_fixture(%{responder_mode: :bot, status: :waiting_on_support})
    answered = session_fixture(%{responder_mode: :human, status: :waiting_on_support})

    due_msg = insert_backdated_customer_msg(human_due, old)
    _bot_msg = insert_backdated_customer_msg(bot_session, old)
    ans_msg = insert_backdated_customer_msg(answered, old)

    assert Enum.map(Pending.due_sessions(now, 10), & &1.session_id) |> Enum.sort() ==
             Enum.sort([human_due.id, answered.id])

    {:ok, %{queued: queued}} = Sweep.run(now)
    assert length(queued) == 2

    # Second sweep is idempotent
    {:ok, %{queued: queued2}} = Sweep.run(now)
    assert queued2 == []

    due_reminder = Enum.find(queued, &(&1.session_id == human_due.id))
    ans_reminder = Enum.find(queued, &(&1.session_id == answered.id))
    assert due_reminder.anchor_message_id == due_msg.id
    assert ans_reminder.anchor_message_id == ans_msg.id

    # Admin replies to `answered` before delivery runs
    admin_scope = Scope.for_user(superadmin_fixture())
    flush_emails()
    {:ok, _, _} = Support.send_admin_message(admin_scope, answered.id, %{body: "Got it!"})

    assert :cancelled == Deliver.run(ans_reminder.id)
    assert Repo.get!(UnansweredReminder, ans_reminder.id).state == :cancelled
    refute_email_sent(to: "ops@example.com")

    assert :sent == Deliver.run(due_reminder.id)
    assert Repo.get!(UnansweredReminder, due_reminder.id).state == :sent
    assert_email_sent(to: "ops@example.com")

    # Running Deliver again on an already-sent reminder is a no-op
    assert :skipped == Deliver.run(due_reminder.id)
  end

  test "expires stuck :sending reminders to :uncertain without resending" do
    now = DateTime.utc_now()
    stale = DateTime.add(now, -20 * 60, :second)
    session = session_fixture(%{responder_mode: :human, status: :waiting_on_support})
    msg = message_fixture(session)

    reminder =
      %UnansweredReminder{}
      |> UnansweredReminder.create_changeset(%{
        session_id: session.id,
        anchor_message_id: msg.id,
        recipient_email: "ops@example.com",
        state: :queued
      })
      |> Repo.insert!()

    Repo.update_all(
      from(r in UnansweredReminder, where: r.id == ^reminder.id),
      set: [state: :sending, claim_token: Ecto.UUID.generate(), claimed_at: stale]
    )

    {:ok, %{expired: 1}} = Sweep.run(now)
    assert Repo.get!(UnansweredReminder, reminder.id).state == :uncertain
    assert :skipped == Deliver.run(reminder.id)
  end

  defp insert_backdated_customer_msg(%Session{} = session, ts) do
    msg = message_fixture(session, %{sender_type: :customer, visibility: :public})
    Repo.update_all(from(m in Message, where: m.id == ^msg.id), set: [inserted_at: ts])
    Repo.get!(Message, msg.id)
  end

  defp flush_emails do
    receive do
      {:email, _} -> flush_emails()
    after
      0 -> :ok
    end
  end
end
