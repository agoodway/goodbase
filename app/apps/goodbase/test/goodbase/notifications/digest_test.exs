defmodule GoodBase.Notifications.DigestTest do
  use GoodBase.DataCase, async: true
  use Mimic

  @moduletag :capture_log

  import GoodBase.NotificationsFixtures

  import GoodBase.AccountsFixtures
  import GoodBase.AuthorizationFixtures

  alias GoodBase.Accounts.AccountUser
  alias GoodBase.Authorization.RolePermission
  alias GoodBase.Notifications
  alias GoodBase.Notifications.{Digest, DigestSchedule, Notification, SendDigestJob}

  setup do
    %{user: user, account: account} = member_with_template_role("member")
    %{scope: account_scope_fixture(user, account), user: user, account: account}
  end

  defp schedule_due(scope, ago_seconds, attrs \\ %{"cadence" => "daily"}) do
    {:ok, _} = Notifications.update_digest_schedule(scope, attrs)

    {1, [schedule]} =
      from(s in DigestSchedule,
        where: s.account_id == ^scope.account.id and s.user_id == ^scope.user.id,
        select: s
      )
      |> Repo.update_all(
        set: [next_send_at: DateTime.add(DateTime.utc_now(), -ago_seconds, :second)]
      )

    schedule
  end

  defp reload(%DigestSchedule{id: id}), do: Repo.get!(DigestSchedule, id)

  defp capture do
    pid = self()

    fn input ->
      send(pid, {:enqueued, input})
      {:ok, Ecto.UUID.generate()}
    end
  end

  defp send_runs do
    Repo.one(
      from r in "runs",
        prefix: "pgflow",
        where: r.flow_slug == "notification_digest_send",
        select: count()
    )
  end

  defp email_off do
    stub(Notifications, :config, fn
      :email_enabled, _default -> false
      key, default -> call_original(Notifications, :config, [key, default])
    end)
  end

  defp later?(a, b), do: DateTime.compare(a, b) == :gt

  describe "dispatch/1" do
    test "enqueues one send for a due schedule and advances it", ctx do
      schedule = schedule_due(ctx.scope, 60)
      runs = send_runs()

      assert %{"dispatched" => 1} = Digest.dispatch()

      assert send_runs() == runs + 1
      assert later?(reload(schedule).next_send_at, DateTime.utc_now())
    end

    test "names the occurrence by the old next send time", ctx do
      schedule = schedule_due(ctx.scope, 60)

      Digest.dispatch(enqueue: capture())

      assert_received {:enqueued, %{"schedule_id" => id, "occurrence" => occurrence}}
      assert id == schedule.id
      {:ok, at, 0} = DateTime.from_iso8601(occurrence)
      assert DateTime.compare(at, schedule.next_send_at) == :eq
    end

    test "after downtime over two send times, sends one digest and moves to the future", ctx do
      schedule = schedule_due(ctx.scope, 2 * 86_400 + 60)

      assert %{"dispatched" => 1} = Digest.dispatch(enqueue: capture())
      assert %{"dispatched" => 0} = Digest.dispatch(enqueue: capture())

      next = reload(schedule).next_send_at
      assert later?(next, DateTime.utc_now())
      refute later?(next, DateTime.add(DateTime.utc_now(), 86_400, :second))
    end

    test "a failed enqueue leaves the schedule due, so the next run retries", ctx do
      schedule = schedule_due(ctx.scope, 60)

      assert %{"dispatched" => 0} = Digest.dispatch(enqueue: fn _ -> {:error, :down} end)
      assert reload(schedule).next_send_at == schedule.next_send_at
    end

    test "with email disabled, enqueues nothing but still advances", ctx do
      schedule = schedule_due(ctx.scope, 60)
      email_off()

      assert %{"dispatched" => 0} = Digest.dispatch(enqueue: capture())

      refute_received {:enqueued, _}
      assert later?(reload(schedule).next_send_at, DateTime.utc_now())
    end

    test "a disabled schedule is not dispatched and its next send stays frozen", ctx do
      schedule = schedule_due(ctx.scope, 60, %{"cadence" => "daily", "enabled" => false})

      assert %{"dispatched" => 0} = Digest.dispatch(enqueue: capture())
      assert reload(schedule).next_send_at == schedule.next_send_at
    end

    test "a schedule not yet due is left alone", ctx do
      {:ok, _} = Notifications.update_digest_schedule(ctx.scope, %{})

      assert %{"dispatched" => 0} = Digest.dispatch(enqueue: capture())
    end

    test "keeps taking batches while they come back full", ctx do
      schedule_due(ctx.scope, 60)

      for _ <- 1..2 do
        user = user_fixture()
        account_user_fixture(user, ctx.account, :member)
        schedule_due(account_scope_fixture(user, ctx.account), 60)
      end

      assert %{"dispatched" => 3} = Digest.dispatch(enqueue: capture(), batch: 2)
    end

    test "skips the run while another holds the lock", ctx do
      schedule_due(ctx.scope, 60)

      # A second session: the test's own sandbox connection could take the lock again.
      {:ok, other} = Postgrex.start_link(Keyword.drop(Repo.config(), [:pool, :pool_size]))

      Postgrex.query!(
        other,
        "SELECT pg_advisory_lock(hashtext('notification_digest_dispatch'))",
        []
      )

      try do
        assert %{"skipped" => true} = Digest.dispatch(enqueue: capture())
        refute_received {:enqueued, _}
      after
        GenServer.stop(other)
      end
    end
  end

  describe "send_occurrence/1" do
    defp flush_emails do
      receive do
        {:email, _} -> flush_emails()
      after
        0 -> :ok
      end
    end

    defp digest_row(user, account, attrs \\ %{}) do
      notification_fixture(
        user,
        account,
        Map.merge(%{email: :digest, params: %{"n" => 1}}, attrs)
      )
    end

    defp schedule_for(scope) do
      {:ok, _} = Notifications.update_digest_schedule(scope, %{})
      Repo.get_by!(DigestSchedule, account_id: scope.account.id, user_id: scope.user.id)
    end

    # An occurrence named one minute ago, cut off now (after the rows above).
    defp occurrence(schedule, cutoff \\ DateTime.utc_now()) do
      flush_emails()

      %{
        "schedule_id" => schedule.id,
        "occurrence" => DateTime.to_iso8601(DateTime.add(cutoff, -60, :second)),
        "cutoff" => DateTime.to_iso8601(cutoff)
      }
    end

    defp pending_count(user, account) do
      Repo.aggregate(
        from(n in Notification,
          where:
            n.user_id == ^user.id and n.account_id == ^account.id and n.email == :digest and
              is_nil(n.digest_sent_at)
        ),
        :count
      )
    end

    defp sent_text do
      assert_received {:email, email}
      refute_received {:email, _}
      email
    end

    test "sends one email of the pending rows, grouped in catalog order, and stamps them", ctx do
      digest_row(ctx.user, ctx.account, %{params: %{"n" => 1}})
      digest_row(ctx.user, ctx.account, %{params: %{"n" => 2}})

      digest_row(ctx.user, ctx.account, %{
        kind: "members:roles_changed",
        params: %{"roles" => ["Member"]}
      })

      schedule = schedule_for(ctx.scope)

      assert {:ok, :sent} = Digest.send_occurrence(occurrence(schedule))

      email = sent_text()
      assert email.to == [{"", ctx.user.email}]
      assert email.subject == "#{ctx.account.name}: your notification digest"

      text = email.text_body
      assert text =~ "Your roles changed (1)"
      assert text =~ "Ping (2)"
      assert :binary.match(text, "Your roles changed (1)") < :binary.match(text, "Ping (2)")
      assert text =~ ~r/[^\n]\n\nPing \(2\)\n/
      assert text =~ "  - Ping 1\n    https://example.test/dashboard/accounts/#{ctx.account.slug}"
      assert text =~ "Change them: https://example.test/settings/#{ctx.account.slug}"

      unsubscribe =
        "https://example.test/unsubscribe-digest/#{ctx.user.id}/#{ctx.account.id}"

      assert text =~ "Stop digest emails: #{unsubscribe}"
      assert email.headers["List-Unsubscribe"] == "<#{unsubscribe}>"
      assert email.headers["List-Unsubscribe-Post"] == "List-Unsubscribe=One-Click"

      assert pending_count(ctx.user, ctx.account) == 0
      assert %{sending_until: nil, completed_occurrence_at: %DateTime{}} = Repo.reload(schedule)
    end

    test "lists read rows, but not stamped or immediate ones", ctx do
      digest_row(ctx.user, ctx.account, %{params: %{"n" => 1}, read_at: DateTime.utc_now()})

      digest_row(ctx.user, ctx.account, %{
        params: %{"n" => 2},
        digest_sent_at: DateTime.utc_now()
      })

      notification_fixture(ctx.user, ctx.account, %{email: :immediate, params: %{"n" => 3}})

      assert {:ok, :sent} = Digest.send_occurrence(occurrence(schedule_for(ctx.scope)))

      text = sent_text().text_body
      assert text =~ "Ping (1)"
      assert text =~ "Ping 1"
      refute text =~ "Ping 2"
      refute text =~ "Ping 3"
    end

    test "lists at most 25 rows per kind and stamps every one", ctx do
      base = DateTime.add(DateTime.utc_now(), -3_600, :second)

      for i <- 1..27 do
        digest_row(ctx.user, ctx.account, %{
          params: %{"n" => i},
          inserted_at: DateTime.add(base, i, :second)
        })
      end

      assert {:ok, :sent} = Digest.send_occurrence(occurrence(schedule_for(ctx.scope)))

      text = sent_text().text_body
      assert text =~ "Ping (27)"
      assert length(Regex.scan(~r/^  - Ping/m, text)) == 25
      assert text =~ "Ping 27"
      refute text =~ "Ping 2\n"
      assert text =~ "  and 2 more"
      assert pending_count(ctx.user, ctx.account) == 0
    end

    test "a quiet day sends nothing and completes the occurrence", ctx do
      schedule = schedule_for(ctx.scope)
      input = occurrence(schedule)

      assert {:ok, :empty} = Digest.send_occurrence(input)
      refute_received {:email, _}

      {:ok, occurrence_at, 0} = DateTime.from_iso8601(input["occurrence"])

      assert DateTime.compare(Repo.reload(schedule).completed_occurrence_at, occurrence_at) ==
               :eq
    end

    test "each account gets its own digest", ctx do
      other = account_fixture()
      account_user_fixture(ctx.user, other, :member)
      digest_row(ctx.user, ctx.account, %{params: %{"n" => 1}})
      digest_row(ctx.user, other, %{params: %{"n" => 2}})

      assert {:ok, :sent} = Digest.send_occurrence(occurrence(schedule_for(ctx.scope)))
      first = sent_text()

      other_scope = account_scope_fixture(ctx.user, other)
      assert {:ok, :sent} = Digest.send_occurrence(occurrence(schedule_for(other_scope)))
      second = sent_text()

      assert first.subject =~ ctx.account.name
      assert first.text_body =~ "Ping 1"
      refute first.text_body =~ "Ping 2"
      assert second.subject =~ other.name
      assert second.text_body =~ "Ping 2"
      refute second.text_body =~ "Ping 1"
    end

    test "a failed send stamps nothing and the next digest sends it all", ctx do
      for n <- 1..3, do: digest_row(ctx.user, ctx.account, %{params: %{"n" => n}})
      schedule = schedule_for(ctx.scope)

      stub(GoodBase.Mailer, :deliver, fn _email -> {:error, :boom} end)
      assert {:ok, :failed} = Digest.send_occurrence(occurrence(schedule))
      assert pending_count(ctx.user, ctx.account) == 3
      assert Repo.reload(schedule).sending_until == nil

      stub(GoodBase.Mailer, :deliver, fn email ->
        call_original(GoodBase.Mailer, :deliver, [email])
      end)

      later = DateTime.add(DateTime.utc_now(), 86_400, :second)
      assert {:ok, :sent} = Digest.send_occurrence(occurrence(schedule, later))
      assert sent_text().text_body =~ "Ping (3)"
      assert pending_count(ctx.user, ctx.account) == 0
    end

    test "a duplicate occurrence sends once", ctx do
      digest_row(ctx.user, ctx.account)
      schedule = schedule_for(ctx.scope)
      input = occurrence(schedule)

      Repo.update_all(from(s in DigestSchedule, where: s.id == ^schedule.id),
        set: [sending_until: DateTime.add(DateTime.utc_now(), 60, :second)]
      )

      assert {:ok, :busy} = Digest.send_occurrence(input)
      assert_raise RuntimeError, ~r/busy/, fn -> SendDigestJob.run(input) end

      Repo.update_all(from(s in DigestSchedule, where: s.id == ^schedule.id),
        set: [sending_until: nil]
      )

      assert %{"outcome" => "sent"} = SendDigestJob.run(input)
      assert %{"outcome" => "done"} = SendDigestJob.run(input)
      assert_received {:email, _}
      refute_received {:email, _}
    end

    test "an expired lease is taken over; a stale occurrence does nothing", ctx do
      digest_row(ctx.user, ctx.account)
      schedule = schedule_for(ctx.scope)
      input = occurrence(schedule)

      Repo.update_all(from(s in DigestSchedule, where: s.id == ^schedule.id),
        set: [sending_until: DateTime.add(DateTime.utc_now(), -1, :second)]
      )

      assert {:ok, :sent} = Digest.send_occurrence(input)

      Repo.update_all(from(s in DigestSchedule, where: s.id == ^schedule.id),
        set: [completed_occurrence_at: DateTime.add(DateTime.utc_now(), 86_400, :second)]
      )

      digest_row(ctx.user, ctx.account)
      assert {:ok, :done} = Digest.send_occurrence(occurrence(schedule))
      assert pending_count(ctx.user, ctx.account) == 1
    end

    test "a row created after the cutoff waits for the next occurrence", ctx do
      schedule = schedule_for(ctx.scope)
      cutoff = DateTime.utc_now()
      digest_row(ctx.user, ctx.account, %{inserted_at: DateTime.add(cutoff, 1, :second)})

      assert {:ok, :empty} = Digest.send_occurrence(occurrence(schedule, cutoff))
      assert pending_count(ctx.user, ctx.account) == 1
    end

    test "a schedule turned off after dispatch is not sent", ctx do
      digest_row(ctx.user, ctx.account)
      schedule = schedule_for(ctx.scope)
      {:ok, _} = Notifications.update_digest_schedule(ctx.scope, %{"enabled" => false})

      assert {:ok, :skipped} = Digest.send_occurrence(occurrence(schedule))
      refute_received {:email, _}
      assert pending_count(ctx.user, ctx.account) == 1
    end

    test "a removed member gets nothing", ctx do
      digest_row(ctx.user, ctx.account)
      schedule = schedule_for(ctx.scope)

      Repo.delete_all(
        from(au in AccountUser,
          where: au.user_id == ^ctx.user.id and au.account_id == ^ctx.account.id
        )
      )

      assert {:ok, :skipped} = Digest.send_occurrence(occurrence(schedule))
      refute_received {:email, _}
    end

    test "a locked member gets nothing and keeps their schedule", ctx do
      owner = user_fixture()
      account_user_fixture(owner, ctx.account, :owner)
      owner_scope = account_scope_fixture(owner, ctx.account)
      digest_row(ctx.user, ctx.account)
      schedule = schedule_for(ctx.scope)
      membership = GoodBase.Accounts.get_account_user(ctx.user, ctx.account)

      {:ok, _} = GoodBase.Accounts.lock_account_member(owner_scope, membership.id)

      assert {:ok, :skipped} = Digest.send_occurrence(occurrence(schedule))
      refute_received {:email, _}
      assert Repo.reload(schedule).enabled
    end

    test "an unconfirmed address gets nothing and the rows wait" do
      account = account_fixture()
      user = unconfirmed_user_fixture()
      account_user_fixture(user, account)
      digest_row(user, account)
      schedule = schedule_for(account_scope_fixture(user, account))

      assert {:ok, :skipped} = Digest.send_occurrence(occurrence(schedule))
      refute_received {:email, _}
      assert pending_count(user, account) == 1
    end

    test "leaves out, but stamps, rows the reader may no longer receive" do
      %{user: user, account: account, role: role} =
        member_with_custom_role(permissions: ["fixture:restricted"])

      digest_row(user, account, %{params: %{"n" => 1}})
      digest_row(user, account, %{kind: "fixture:restricted_ping", params: %{"n" => 2}})
      digest_row(user, account, %{kind: "gone:kind"})
      Repo.delete_all(from rp in RolePermission, where: rp.role_id == ^role.id)
      schedule = schedule_for(account_scope_fixture(user, account))

      assert {:ok, :sent} = Digest.send_occurrence(occurrence(schedule))

      text = sent_text().text_body
      assert text =~ "Ping 1"
      refute text =~ "Restricted ping"
      refute text =~ "gone"
      assert pending_count(user, account) == 0
    end

    test "a source that raises shows the kind label", ctx do
      digest_row(ctx.user, ctx.account, %{params: %{"raise" => true}})

      assert {:ok, :sent} = Digest.send_occurrence(occurrence(schedule_for(ctx.scope)))
      assert sent_text().text_body =~ "  - Ping\n"
    end

    test "a kind switched off after creation still sends its pending rows", ctx do
      {:ok, _} =
        Notifications.update_preferences(ctx.scope, [
          %{kind: "fixture:ping", channel: :email, delivery: :digest}
        ])

      actor = user_fixture()
      account_user_fixture(actor, ctx.account, :member)

      {:ok, 1} =
        Notifications.notify(ctx.account.id, "fixture:ping", [ctx.user.id],
          params: %{"n" => 7},
          actor_user_id: actor.id
        )

      {:ok, _} =
        Notifications.update_preferences(ctx.scope, [
          %{kind: "fixture:ping", channel: :email, delivery: :off}
        ])

      assert {:ok, :sent} = Digest.send_occurrence(occurrence(schedule_for(ctx.scope)))
      assert sent_text().text_body =~ "Ping 7"
    end

    test "with email disabled, touches nothing", ctx do
      digest_row(ctx.user, ctx.account)
      schedule = schedule_for(ctx.scope)
      email_off()

      assert {:ok, :done} = Digest.send_occurrence(occurrence(schedule))
      assert Repo.reload(schedule) == schedule
      assert pending_count(ctx.user, ctx.account) == 1
    end

    test "telemetry carries the account and outcome only", ctx do
      digest_row(ctx.user, ctx.account)
      schedule = schedule_for(ctx.scope)

      ref =
        :telemetry_test.attach_event_handlers(self(), [
          [:goodbase, :notifications, :digest, :stop]
        ])

      on_exit(fn -> :telemetry.detach(ref) end)
      account_id = ctx.account.id

      {:ok, :sent} = Digest.send_occurrence(occurrence(schedule))

      assert_receive {[:goodbase, :notifications, :digest, :stop], ^ref, %{count: 1},
                      %{account_id: ^account_id} = metadata}

      assert metadata == %{account_id: account_id, outcome: :sent}
    end
  end
end
