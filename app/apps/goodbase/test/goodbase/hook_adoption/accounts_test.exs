if String.starts_with?(System.get_env("MIX_TEST_PARTITION", ""), "_hooks4a_race_") do
  defmodule GoodBase.HookAdoption.AccountsTest do
    use ExUnit.Case, async: false
    import GoodBase.AccountsFixtures
    import GoodBase.AuthorizationFixtures
    alias Ecto.Adapters.SQL.Sandbox
    alias GoodBase.{Accounts, Repo}
    alias GoodBase.Hooks.Handler
    alias GoodBase.HooksFixtures.Invitation
    alias GoodBase.HooksFixtures.RecordingDelivery

    defmodule Seats do
      @behaviour GoodBase.Hooks.Provider
      @behaviour GoodBase.Hooks.Callback
      @behaviour GoodBase.Hooks.Observer
      def handlers do
        [
          %Handler{
            key: "accounts.member.invite",
            kind: :check,
            version: 1,
            id: "seats",
            callback: __MODULE__
          },
          %Handler{
            key: "accounts.member.invited",
            kind: :emit,
            version: 1,
            id: "notice",
            mode: :live,
            callback: __MODULE__
          }
        ]
      end

      def call(%{context: %{account_id: id}}, _) do
        if barrier = Process.delete({__MODULE__, :barrier}), do: barrier.()

        if length(Accounts.list_account_members(id)) >= 2,
          do: {:error, :seat_limit_reached},
          else: :ok
      end

      def handle(_, _), do: :ok
    end

    defp blocked_by_caller?(backend, deadline) do
      case Repo.query!("SELECT pg_backend_pid() = ANY(pg_blocking_pids($1))", [backend]).rows do
        [[true]] ->
          true

        [[false]] ->
          System.monotonic_time(:millisecond) < deadline and blocked_by_caller?(backend, deadline)
      end
    end

    test "independent callers compete for one remaining seat under the account lock" do
      parent = self()
      previous = :persistent_term.get(GoodBase.Hooks)
      on_exit(fn -> :persistent_term.put(GoodBase.Hooks, previous) end)

      Invitation.install!(providers: [Seats], delivery: {RecordingDelivery, parent})

      [a, b] =
        Sandbox.unboxed_run(Repo, fn ->
          owner = user_fixture(%{email: "#{Ecto.UUID.generate()}@example.com"})

          for _ <- 1..2 do
            account = account_fixture(%{name: Ecto.UUID.generate()})
            account_user_fixture(owner, account, :owner)
            account_scope_fixture(owner, account)
          end
        end)

      failed = "#{Ecto.UUID.generate()}@example.com"

      contender =
        Task.async(fn ->
          Sandbox.unboxed_run(Repo, fn ->
            [[backend]] = Repo.query!("SELECT pg_backend_pid()").rows
            send(parent, {:ready, backend})

            receive do
              :go -> Accounts.invite_user_to_account(a, failed, [])
            after
              10_000 -> flunk("first seat check never ran")
            end
          end)
        end)

      assert_receive {:ready, backend}, 5000

      Process.put({Seats, :barrier}, fn ->
        send(contender.pid, :go)
        assert blocked_by_caller?(backend, System.monotonic_time(:millisecond) + 5000)
        send(parent, :contended)
      end)

      assert {:ok, member} =
               Sandbox.unboxed_run(Repo, fn ->
                 Accounts.invite_user_to_account(a, "#{Ecto.UUID.generate()}@example.com", [])
               end)

      assert_received :contended
      assert {:error, :seat_limit_reached} = Task.await(contender)
      assert_receive {:committed, event, [_]}
      assert event.data["account_user_id"] == member.id
      refute_received {:committed, _, _}

      Sandbox.unboxed_run(Repo, fn ->
        refute Accounts.get_user_by_email(failed)
        assert length(Accounts.list_account_members(a.account.id)) == 2
        assert {:ok, _} = Accounts.invite_user_to_account(b, failed, [])
      end)
    end
  end
else
  defmodule GoodBase.HookAdoption.AccountsTest do
    use GoodBase.DataCase, async: false
    import GoodBase.AccountsFixtures
    alias GoodBase.{Accounts, Authorization, TestEnv}
    alias GoodBase.Accounts.{Account, Lifecycle, Scope}
    alias GoodBase.Accounts.Lifecycle.Operations
    alias GoodBase.Hooks.{Context, Handler, Runtime}
    alias GoodBase.HooksFixtures.{FakeActivation, FakeAdmission, RecordingCallback}
    alias GoodBase.Notifications.Notification

    defmodule Legacy do
      use Lifecycle

      def before_create_account(attrs, owner), do: record(:before_create_account, [attrs, owner])

      def after_create_account(account, owner, opts) do
        role = Authorization.template_role(account.id, "owner")
        members = Accounts.list_account_members(account.id)

        record(:after_create_account, [
          account,
          owner,
          opts,
          role.id,
          Enum.map(members, & &1.user_id)
        ])
      end

      def before_set_account_status(scope, account, status),
        do: record(:before_set_account_status, [scope, account.status, status])

      for callback <- [
            :before_unlock_member,
            :before_delete_member,
            :after_delete_member,
            :before_delete_account,
            :after_delete_account,
            :before_delete_user,
            :after_delete_user
          ] do
        def unquote(callback)(scope, target) do
          record(unquote(callback), [scope, target.id, Repo.reload(target) != nil])
        end
      end

      defp record(callback, args) do
        send(self(), {:legacy, callback, args, Repo.managed_transaction?()})
        if Process.get(:veto) == callback, do: {:error, :blocked}, else: :ok
      end
    end

    setup do
      owner = user_fixture()
      {:ok, account} = Accounts.create_account_with_owner(%{name: "Original"}, owner)
      {:ok, scope} = Authorization.load_scope(Scope.for_user(owner), account)
      TestEnv.put_env_on_exit(:goodbase, :extra_lifecycle_hooks, disabled: false, first: Legacy)
      TestEnv.put_env_on_exit(:goodbase, Accounts, lifecycle_hooks: [])
      %{scope: scope, account: account, owner: owner}
    end

    test "creation veto precedes insertion and provisioning follows role and owner seeding", %{
      owner: owner
    } do
      attrs = %{name: "Private"}
      Process.put(:veto, :before_create_account)
      assert {:error, :blocked} = Accounts.create_account(attrs)
      assert_received {:legacy, :before_create_account, [^attrs, nil], true}
      refute Repo.get_by(Account, attrs)
      refute_received {:legacy, :after_create_account, _, _}
      Process.delete(:veto)
      assert {:ok, account} = Accounts.create_account(attrs)
      assert_received {:legacy, :after_create_account, [^account, nil, [], _, []], true}
      id = owner.id
      assert {:ok, owned} = Accounts.create_account_with_owner(%{name: "Owned"}, owner)
      assert_received {:legacy, :after_create_account, [^owned, ^owner, [], _, [^id]], true}
    end

    test "direct status has nil scope and skips unchanged status", %{account: account} do
      assert {:ok, _} = Accounts.set_account_status(account, :suspended)
      assert_received {:legacy, :before_set_account_status, [nil, :active, :suspended], true}
      assert {:ok, _} = Accounts.set_account_status(account, :suspended)
      refute_received {:legacy, _, _, _}
    end

    test "both member callbacks see the row and a late veto restores notifications", %{
      scope: scope
    } do
      {:ok, member} = Accounts.invite_user_to_account(scope, unique_user_email(), [])
      id = member.id

      notification =
        Repo.get_by!(Notification, account_id: member.account_id, user_id: member.user_id)

      Process.put(:veto, :after_delete_member)
      assert {:error, :blocked} = Accounts.delete_account_member(scope, id)
      assert_received {:legacy, :before_delete_member, [^scope, ^id, true], true}
      assert_received {:legacy, :after_delete_member, [^scope, ^id, true], true}
      assert Repo.reload!(member)
      assert Repo.reload!(notification)
    end

    test "offboarding callbacks straddle deletion and a late veto restores rows", %{
      scope: scope,
      account: account
    } do
      id = account.id
      Process.put(:veto, :after_delete_account)
      assert {:error, :blocked} = Accounts.delete_account(scope, account)
      assert_received {:legacy, :before_delete_account, [^scope, ^id, true], true}
      assert_received {:legacy, :after_delete_account, [^scope, ^id, false], true}
      assert Repo.reload!(scope.account_user)

      other = user_scope_fixture()
      uid = other.user.id
      Process.put(:veto, :after_delete_user)
      assert {:error, :blocked} = Accounts.delete_user(other, other.user)
      assert_received {:legacy, :before_delete_user, [^other, ^uid, true], true}
      assert_received {:legacy, :after_delete_user, [^other, ^uid, false], true}
      assert Repo.reload!(other.user)
    end

    defmodule Primary do
      use Lifecycle

      def before_create_account(_, _) do
        send(self(), :primary)
        :ok
      end
    end

    test "direct checks run extras and primary in order before native priorities" do
      TestEnv.merge_keyword_env(:goodbase, Accounts, lifecycle_hooks: [Primary])
      install()
      assert :ok = Lifecycle.validate!()
      assert :ok = Lifecycle.run_hooks(:before_create_account, [%{}, nil])
      {:messages, messages} = Process.info(self(), :messages)

      assert Enum.flat_map(messages, fn
               {:legacy, :before_create_account, [%{}, nil], false} -> [:extra]
               :primary -> [:primary]
               {:called, _, %{key: "accounts.create"}, _, false} -> [:native]
               _ -> []
             end) == [:extra, :primary, :native]
    end

    defmodule Native do
      @behaviour GoodBase.Hooks.Provider
      def handlers do
        for d <- Operations.hooks() do
          %Handler{
            key: d.key,
            id: d.key,
            version: 1,
            kind: d.kind,
            priority: -100,
            callback: RecordingCallback
          }
        end
      end
    end

    defmodule Conflict do
      @behaviour GoodBase.Hooks.Provider
      def handlers do
        handler = Enum.find(Native.handlers(), &(&1.key == "accounts.create"))
        [struct!(handler, Process.get(:registration))]
      end
    end

    defp install(opts \\ [providers: [Native]]) do
      previous = GoodBase.Hooks.runtime()
      on_exit(fn -> :persistent_term.put(GoodBase.Hooks, previous) end)

      rt =
        Runtime.build!(
          Keyword.put(opts, :sources, [Lifecycle.Invitation, Lifecycle.MemberEvents, Operations])
        )

      :persistent_term.put(GoodBase.Hooks, rt)
      rt
    end

    test "private legacy veto precedes negative priorities and native veto rolls back seeded roles" do
      install()
      attrs = %{name: "Private", account_id: Ecto.UUID.generate()}
      Process.put(:veto, :before_create_account)
      assert {:error, :blocked} = Accounts.create_account(attrs)
      refute_received {:called, _, _, _, _}
      Process.delete(:veto)
      RecordingCallback.script("accounts.create", {:error, :quota})
      assert {:error, :quota} = Accounts.create_account(attrs)
      assert_received {:called, _, %{key: "accounts.create", context: ctx}, data, true}
      assert ctx == Context.installation!(nil)
      assert data == %{}
      refute_received {:legacy, :after_create_account, _, _}

      RecordingCallback.script("accounts.create", :ok)
      RecordingCallback.script("accounts.provision", {:error, :provision_failed})
      assert {:error, :provision_failed} = Accounts.create_account(attrs)
      assert_received {:legacy, :after_create_account, [account, nil, [], _, []], true}
      assert_received {:called, _, %{key: "accounts.provision", context: context}, input, true}
      assert context.account_id == account.id
      assert input == %{}
      refute Repo.reload(account)
      refute Authorization.template_role(account.id, "owner")
    end

    test "status uses the locked target and handles direct reactivation", %{account: account} do
      install()
      RecordingCallback.script("accounts.status.change", {:error, :hold})
      assert {:error, :hold} = Accounts.set_account_status(account, :suspended)
      assert Repo.reload!(account).status == :active
      RecordingCallback.script("accounts.status.change", :ok)
      assert {:ok, _} = Accounts.set_account_status(account, :suspended)
      assert {:ok, _} = Accounts.set_account_status(account, :active)
      assert_received {:called, _, %{context: ctx}, %{"status" => "active"}, true}
      assert ctx.account_id == account.id
      assert ctx.scope.account.status == :suspended
    end

    test "member check sees locked grants while legacy retains caller scope", %{
      scope: scope,
      account: account
    } do
      {:ok, member} = Accounts.invite_user_to_account(scope, unique_user_email(), [])
      stale = %{scope | owner?: false, permissions: MapSet.new()}
      install()
      RecordingCallback.script("accounts.member.delete", {:error, :hold})
      assert {:error, :hold} = Accounts.delete_account_member(stale, member.id)
      assert_received {:legacy, :before_delete_member, [^stale, _, true], true}
      assert_received {:called, _, %{key: "accounts.member.delete", context: ctx}, _, true}
      assert {:ok, resolved} = Authorization.resolve(scope.user, account)
      assert ctx.scope == Map.merge(stale, resolved)
      refute_received {:legacy, :after_delete_member, _, _}
      assert Repo.reload!(member)
    end

    test "member unlock check sees locked grants, rolls back on veto, and skips unchanged state",
         %{
           scope: scope,
           account: account
         } do
      {:ok, member} = Accounts.invite_user_to_account(scope, unique_user_email(), [])
      {:ok, locked} = Accounts.lock_account_member(scope, member.id)
      id = member.id
      stale = %{scope | owner?: false, permissions: MapSet.new()}
      install()

      RecordingCallback.script("accounts.member.unlock", {:error, :seat_limit_reached})
      assert {:error, :seat_limit_reached} = Accounts.unlock_account_member(stale, id)
      assert_received {:legacy, :before_unlock_member, [^stale, ^id, true], true}

      assert_received {:called, _, %{key: "accounts.member.unlock", context: ctx}, data, true}
      assert data == %{"account_user_id" => member.id, "user_id" => member.user_id}
      assert {:ok, resolved} = Authorization.resolve(scope.user, account)
      assert ctx.scope == Map.merge(stale, resolved)
      assert Repo.reload!(locked).locked_at != nil

      RecordingCallback.script("accounts.member.unlock", :ok)
      assert {:ok, unlocked} = Accounts.unlock_account_member(stale, id)
      assert is_nil(unlocked.locked_at)
      assert_received {:legacy, :before_unlock_member, [^stale, ^id, true], true}
      assert_received {:called, _, %{key: "accounts.member.unlock"}, _, true}

      assert {:ok, _} = Accounts.unlock_account_member(stale, id)
      refute_received {:legacy, :before_unlock_member, _, _}
      refute_received {:called, _, %{key: "accounts.member.unlock"}, _, _}
    end

    test "member unlock accepts plugin check handlers when active", %{scope: scope} do
      {:ok, member} = Accounts.invite_user_to_account(scope, unique_user_email(), [])
      {:ok, _} = Accounts.lock_account_member(scope, member.id)
      plugin = "test.seats"

      handler = %Handler{
        key: "accounts.member.unlock",
        id: "seats",
        kind: :check,
        version: 1,
        owner: {:plugin, plugin},
        callback: RecordingCallback
      }

      install(admission: {FakeAdmission, [handler]}, activation: {FakeActivation, self()})
      binding = FakeActivation.enable(member.account_id, plugin, ["seats"])

      RecordingCallback.script("seats", fn inv, data ->
        assert inv.binding == binding
        assert data == %{"account_user_id" => member.id, "user_id" => member.user_id}
        {:error, :seat_limit_reached}
      end)

      assert {:error, :seat_limit_reached} = Accounts.unlock_account_member(scope, member.id)
      assert Repo.reload!(member).locked_at != nil

      FakeActivation.disable(member.account_id, plugin)
      assert {:ok, unlocked} = Accounts.unlock_account_member(scope, member.id)
      assert is_nil(unlocked.locked_at)
    end

    test "legacy validation rejects malformed entries before dispatch" do
      install()
      TestEnv.merge_keyword_env(:goodbase, Accounts, lifecycle_hooks: [Native])
      assert_raise ArgumentError, ~r/must implement/, &Lifecycle.validate!/0
    end

    test "member cleanup selects the active binding after legacy cleanup and veto restores it", %{
      scope: scope
    } do
      {:ok, member} = Accounts.invite_user_to_account(scope, unique_user_email(), [])

      notification =
        Repo.get_by!(Notification, account_id: member.account_id, user_id: member.user_id)

      id = make_ref()

      :ok =
        :telemetry.attach(
          id,
          [:goodbase, :accounts, :member_removed],
          &__MODULE__.removed/4,
          self()
        )

      on_exit(fn -> :telemetry.detach(id) end)

      TestEnv.put_env_on_exit(:goodbase, GoodBase.Audit,
        api_key: "sk_test",
        base_url: "https://goodaudit.test"
      )

      plugin = "test.cleanup"

      handler = %Handler{
        key: "accounts.member.cleanup",
        id: "cleanup",
        kind: :action,
        version: 1,
        owner: {:plugin, plugin},
        callback: RecordingCallback
      }

      install(admission: {FakeAdmission, [handler]}, activation: {FakeActivation, self()})
      binding = FakeActivation.enable(member.account_id, plugin, ["cleanup"])

      RecordingCallback.script("cleanup", fn inv, data ->
        assert inv.binding == binding
        assert data == %{"account_user_id" => member.id, "user_id" => member.user_id}
        assert_received {:legacy, :after_delete_member, _, true}
        assert Repo.reload!(member)
        refute Repo.reload(notification)
        {:error, :in_use}
      end)

      assert {:error, :in_use} = Accounts.delete_account_member(scope, member.id)
      assert Repo.reload!(notification)
      refute_received {:removed, _, _}
      assert removal_audits() == []
      FakeActivation.disable(member.account_id, plugin)
      assert :ok = Accounts.delete_account_member(scope, member.id)
      assert_received {:removed, metadata, false}

      assert metadata == %{
               account_id: member.account_id,
               account_user_id: member.id,
               user_id: member.user_id
             }

      refute_received {:removed, _, _}
      assert removal_audits() == [member.id]
    end

    def removed(_, _, metadata, pid),
      do: send(pid, {:removed, metadata, Repo.managed_transaction?()})

    defp removal_audits do
      for %{"entry" => %{"action" => "member.removed", "resource_id" => id}} <-
            Repo.all(
              from r in "runs",
                prefix: "pgflow",
                where: r.flow_slug == "audit_deliver",
                select: r.input
            ),
          do: id
    end

    test "after-delete actions see absent rows and veto the whole operation", %{
      scope: scope,
      account: account
    } do
      install()
      other = user_scope_fixture()

      for {key, row, delete} <- [
            {"accounts.cleanup", account, fn -> Accounts.delete_account(scope, account) end},
            {"accounts.user.cleanup", other.user,
             fn -> Accounts.delete_user(other, other.user) end}
          ] do
        RecordingCallback.script(key, fn _, _ ->
          refute Repo.reload(row)
          {:error, :retain}
        end)

        assert {:error, :retain} = delete.()
        assert Repo.reload!(row)
      end

      assert Repo.reload!(scope.account_user)
      assert_received {:called, _, %{key: "accounts.delete"}, _, true}
      assert_received {:called, _, %{key: "accounts.user.delete"}, _, true}
    end

    for registration <- [
          [legacy: [{Legacy, :before_create_account}]],
          [id: "lifecycle.before_create_account.slot_0"]
        ] do
      test "reject overlap before callbacks for #{inspect(registration)}" do
        Process.put(:registration, unquote(Macro.escape(registration)))
        rt = install(providers: [Conflict])

        assert_raise ArgumentError, ~r/Conflict.*slot 0.*Legacy.before_create_account\/2/, fn ->
          Operations.validate_overlap!(rt, Lifecycle.hooks())
        end

        assert_raise ArgumentError, ~r/overlaps/, fn ->
          Accounts.create_account(%{name: "Conflict"})
        end

        refute_received {:legacy, _, _, _}
      end
    end
  end
end
