if Code.ensure_loaded?(GoodBase.Observability.Collector) and
     Code.ensure_loaded?(GoodBase.Issues.LocalWriter) do
  defmodule GoodBase.Runtime.InvitationWorkflowTest do
    use GoodBaseWeb.ConnCase, async: false

    import Phoenix.LiveViewTest
    import GoodBase.AccountsFixtures
    import GoodBase.AuthorizationFixtures, only: [account_scope_fixture: 2]
    import GoodBase.TestEnv, only: [put_env_on_exit: 3]

    alias GoodBase.{Accounts, Authorization, Repo}
    alias GoodBase.Issues.{LocalWriter, Occurrence, TelemetryCapture}
    alias GoodBase.Observability.{Collector, Writer}
    alias GoodBase.Runtime.Fixtures
    alias GoodBase.Runtime.Production
    alias GoodBase.Runtime.Production.{Audit, Policy}
    alias GoodBase.Runtime.Production.Directory.Storage
    alias GoodBase.Runtime.Production.Storage.Incident

    defmodule Hook do
      use GoodBase.Accounts.Lifecycle

      def before_invite_member(_, "veto@example.com", _), do: {:error, :seat_limit}
      def before_invite_member(_, "slow@example.com", _), do: Process.sleep(300)
      def before_invite_member(_, _, _), do: :ok
    end

    setup :register_and_log_in_user

    setup %{user: user} = tags do
      put_env_on_exit(:goodbase, Accounts, lifecycle_hooks: [Hook])
      account = account_fixture()
      account_user_fixture(user, account, tags[:role] || :owner)
      %{account: account, scope: account_scope_fixture(user, account)}
    end

    @tag role: :admin
    test "returned errors keep revision-one classifications without exception issues", c do
      put_env_on_exit(:goodbase_issues, :local_enabled, true)
      start_supervised!(LocalWriter)
      start_supervised!({TelemetryCapture, attach_logger: false})
      advance = metrics_clock()
      boot(c)
      owner = Authorization.template_role(c.account.id, "owner")
      {:ok, view, _} = live(c.conn, "/dashboard/accounts/#{c.account.slug}/users/new")

      for {email, roles, expected} <- [
            {"invalid", [], "invalid"},
            {c.user.email, [], "invalid"},
            {"denied@example.com", [owner.id], "rejected"},
            {"veto@example.com", [], "unknown"}
          ] do
        render_submit(element(view, "#account-user-form"), %{
          "email" => email,
          "role_ids" => roles
        })

        assert has_element?(view, "#account-user-form")
        advance.()
        assert {:ok, %{rows: [%{count: 1, outcome: ^expected}]}} = checkout()
      end

      assert :ok = LocalWriter.flush()
      assert Repo.all(Occurrence) == []
      assert Repo.all(Incident) == []
    end

    test "a failed metrics write cannot block capture, and losing Runtime does not lose totals",
         c do
      boot(c)
      advance = metrics_clock()
      assert {:ok, _} = Accounts.invite_user_to_account(c.scope, "first@example.com", [])
      advance.()
      parent = self()

      persist = fn
        %{rows: []} ->
          :ok

        batch ->
          send(parent, {:write, batch, self()})

          receive do
            :ack -> :ok
          end
      end

      schedule = fn pid, msg, _ -> send(parent, {:timer, pid, msg}) end
      writer = start_supervised!({Writer, persist: persist, schedule: schedule})
      assert_receive {:timer, ^writer, flush}
      send(writer, flush)
      assert_receive {:write, first, worker}, 1000
      assert %{coverage: :partial, rows: [%{count: 1, outcome: "success"}]} = first
      Process.exit(worker, :kill)
      assert_receive {:timer, ^writer, retry}, 1000
      assert Writer.status().pending
      save(c)
      stop_supervised!(Production.Collector)
      assert {:ok, _} = Accounts.invite_user_to_account(c.scope, "last@example.com", [])
      advance.()
      send(writer, retry)
      assert_receive {:write, ^first, probe}, 1000
      send(probe, :ack)
      assert_receive {:write, %{rows: [%{count: 2, outcome: "success"}]}, second}, 1000
      send(second, :ack)
      assert_receive {:timer, ^writer, _}, 1000
      refute Writer.status().pending
    end

    # Checks out and acknowledges one batch, as the writer does after a write.
    defp checkout do
      with {:ok, batch, _} <- Collector.checkout() do
        :ok = Collector.ack(batch.batch_id)
        {:ok, batch}
      end
    end

    defp metrics_clock do
      time = :atomics.new(1, [])
      clock = fn -> :atomics.get(time, 1) end
      start_supervised!({Collector, clock: clock, monotonic: clock})

      fn ->
        :atomics.add(time, 1, 60)
        Collector.tick()
      end
    end

    defp save(c) do
      {:ok, view, _} = live(c.conn, "/dashboard/accounts/#{c.account.slug}/users/new")
      render_submit(element(view, "#account-user-form"), %{"email" => "slow@example.com"})
      await_seal(200)
    end

    defp await_seal(attempts) do
      case Repo.all(Incident) do
        [%Incident{state: :sealed, projection: "prod-operation-v1", link: :off} = incident] ->
          incident

        rows ->
          assert rows == [] or match?([%Incident{state: :pending}], rows)
          assert attempts > 0, "invitation never sealed"
          Process.sleep(10)
          await_seal(attempts - 1)
      end
    end

    defp boot(c) do
      Audit.Admission.init()
      aliases = %{{"GoodBaseWeb.AccountUserFormComponent", "save"} => "members.add"}
      rule = %{id: "slow", kind: :slow_liveview, action: "members.add", threshold_ms: 250}
      id = c.account.id

      account = %{
        id: id,
        aliases: aliases,
        rules: [rule],
        capture_units: ["members.add"]
      }

      {:ok, policy} =
        Policy.parse(enabled: true, deployment: "test", policy_version: 1, accounts: [account])

      sources = %{pin: fn -> Storage.pin("test") end, ledger_ready: &Audit.ready/0}
      Fixtures.start_production!(policy, sources: sources)
    end
  end
end
