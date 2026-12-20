if (System.get_env("MIX_TEST_PARTITION") || "") =~ ~r/^_spending_race_[0-9]+$/ do
  defmodule GoodBase.Support.PaidTakeoverRaceTest do
    use ExUnit.Case, async: false
    import Ecto.Query
    import GoodBase.AccountsFixtures
    import GoodBase.SupportFixtures
    alias Ecto.Adapters.SQL.Sandbox
    alias GoodBase.{Repo, Spending, SpendingFixtures, TestEnv}
    alias GoodBase.Spending.{Gate, Settlement}
    alias GoodBase.Support.{Message, ResponderRegistry, ResponderRunner}
    alias GoodBase.Support.Paid.{GrokAdapter, Turn}
    alias GoodBase.Support.Responders.Grok

    @tag :committed
    test "a paid claim waits for an in-progress takeover and refuses the old bot session" do
      supervisor = start_supervised!(Task.Supervisor)

      Sandbox.unboxed_run(Repo, fn ->
        {session, paid, body, admin} = prepare()

        assert {:ok, {:reserved, call}} =
                 Gate.reserve(paid.scope, paid.execution_id, "round:0", body)

        {:ok, task} =
          Repo.transact(fn ->
            assert {:ok, _} = GoodBase.Support.take_over_session(admin, session.id)

            task =
              Task.Supervisor.async(supervisor, fn ->
                Sandbox.unboxed_run(Repo, fn -> Gate.claim(paid.scope, call, body) end)
              end)

            wait_for_claim(task)
            {:ok, task}
          end)

        assert {:error, :forbidden} = Task.await(task)
        Settlement.cancel(call.id)
        assert %{state: "cancelled", units: %{}} = Repo.reload!(call)
      end)
    end

    @tag :committed
    test "an independent duplicate during provider IO leaves the active responder in charge" do
      supervisor = start_supervised!(Task.Supervisor)
      parent = self()

      Sandbox.unboxed_run(Repo, fn ->
        {session, paid, _, _} = prepare()
        trigger = paid.turn.trigger_id

        plug = fn conn ->
          # A worker on another node has its own local Registry.
          Registry.unregister(ResponderRegistry, {:session, session.id})
          send(parent, {:provider, self()})

          receive do
            :release ->
              Req.Test.json(conn, %{
                id: "reply-#{trigger}",
                choices: [%{message: %{content: "Answer"}, finish_reason: "stop"}],
                usage: %{prompt_tokens: 10, completion_tokens: 2}
              })
          after
            10_000 -> raise "provider timed out"
          end
        end

        TestEnv.merge_keyword_env(:goodbase_support, :responder,
          api_key: "recording",
          model: "grok",
          stream: false,
          req_options: [plug: plug]
        )

        TestEnv.put_env_on_exit(:goodbase_support, :on_responder_error, :handoff)

        worker =
          Task.Supervisor.async(supervisor, fn ->
            Sandbox.unboxed_run(Repo, fn -> ResponderRunner.run_sync(session.id, trigger) end)
          end)

        assert_receive {:provider, pid}, 5000
        assert :in_progress = Turn.step(paid, 0, "round:0", fn -> flunk("duplicate step") end)
        assert {:ok, :noop} = ResponderRunner.run_sync(session.id, trigger)
        assert Repo.reload!(session).responder_mode == :bot
        assert Repo.reload!(paid.turn).state == "running"
        send(pid, :release)
        assert {:ok, :reply} = Task.await(worker)
        assert Repo.reload!(paid.turn).state == "completed"

        assert [%{body: "Answer"}] =
                 Repo.all(
                   from m in Message, where: m.session_id == ^session.id and m.sender_type == :bot
                 )

        refute_received {:provider, _}
      end)
    end

    defp wait_for_claim(task) do
      result =
        Repo.query!(
          "SELECT EXISTS(SELECT 1 FROM pg_stat_activity WHERE pg_backend_pid() = ANY(pg_blocking_pids(pid)))"
        )

      if result.rows == [[false]] do
        assert is_nil(Task.yield(task, 10)), "claim completed during the uncommitted takeover"
        wait_for_claim(task)
      end
    end

    defp prepare do
      %{account: account, user: user} = scoped_member_fixture(:owner)
      session = session_fixture(%{account_id: account.id, user_id: user.id, responder_mode: :bot})
      trigger = message_fixture(session, %{sender_user_id: user.id})
      admin = user_scope_fixture(superadmin_fixture())
      line = %{"rate" => 1, "block" => 1, "minimum" => 0, "increment" => 1}
      limits = %{"calls" => 10, "money" => 200_000}

      op =
        SpendingFixtures.operation("support", %{
          adapter: GrokAdapter,
          permission: "support:create",
          policy: %{
            classification: "internal",
            redaction: "strict",
            model: "grok",
            overhead_tokens: 100,
            tools: ~w(create_support_ticket capture_visitor_email escalate_to_human)
          },
          maximum: %{"input_tokens" => 16_000, "output_tokens" => 100},
          lines: %{"input_tokens" => line, "output_tokens" => line},
          lifetime: limits,
          price_ceiling: 16_100
        })

      SpendingFixtures.install(%{"chat" => op}, enabled: true)

      for target <- [
            "installation",
            "account/" <> account.id,
            "principal/" <> user.id,
            "operation/#{account.id}/chat",
            "provider/recording",
            "sku/tiny"
          ] do
        assert {:ok, %{revision: rev}} = Spending.policy(admin, target)
        assert {:ok, _} = Spending.set_policy(admin, target, rev, limits, "setup")
      end

      opts = [module: Grok, billing: {:spending, member: "chat"}, max_tokens: 100]
      TestEnv.put_env_on_exit(:goodbase_support, :bot_enabled, true)
      TestEnv.put_env_on_exit(:goodbase_support, :responder, opts)
      assert {:ok, paid} = Turn.prepare(trigger, %{session: session, opts: opts})

      {session, paid,
       Jason.encode!(%{
         model: "grok",
         tools: Enum.map(op.policy.tools, &%{function: %{name: &1}}),
         max_tokens: 100,
         stream: false
       }), admin}
    end
  end
end
