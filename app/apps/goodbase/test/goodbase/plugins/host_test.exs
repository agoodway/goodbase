defmodule GoodBase.Plugins.HostTest do
  use ExUnit.Case, async: false
  import Ecto.Query
  import GoodBase.AccountsFixtures
  import GoodBase.AuthorizationFixtures
  alias Ecto.Adapters.SQL.Sandbox
  alias GoodBase.Accounts.Scope
  alias GoodBase.Plugins

  alias GoodBase.Plugins.{
    Activation,
    Binding,
    Catalog,
    Host,
    Installation,
    Projections,
    Settings,
    Store
  }

  alias GoodBase.Repo
  alias GoodBase.TestEnv

  @id "acme.host_test"
  @cap "receive_events"

  defp connections do
    Sandbox.mode(Repo, :auto)
    on_exit(fn -> Sandbox.mode(Repo, :manual) end)
    admin = superadmin_fixture()
    account = account_fixture()

    on_exit(fn ->
      Repo.delete_all(from b in Binding, where: b.plugin_id == @id)
      Repo.delete_all(from i in Installation, where: i.plugin_id == @id)
      Repo.delete!(account)
      Repo.delete!(admin)
    end)

    %{admin: Scope.for_user(admin), account: account.id}
  end

  setup tags do
    if tags[:connections], do: connections(), else: sandbox(tags)
  end

  defp sandbox(tags) do
    GoodBase.DataCase.setup_sandbox(tags)
    %{user: user, account: account} = member_with_template_role("owner")

    %{
      admin: Scope.for_user(superadmin_fixture()),
      owner: account_scope_fixture(user, account),
      account: account.id
    }
  end

  defp catalog(mode) do
    descriptor = %{
      activation: mode,
      registrations: [],
      id: @id,
      app: :goodbase,
      version: to_string(Application.spec(:goodbase, :vsn)),
      schema: nil
    }

    entry = %{
      contract_id: to_string(mode),
      settings_version: 1,
      capabilities: [@cap],
      settings: %{},
      secret_slots: %{},
      dependencies: %{},
      overrides: %{},
      workers: %{},
      surface: %{permissions: [], operations: %{}, missing: %{}},
      live: []
    }

    %Catalog{order: [@id], by_id: %{@id => descriptor}, activation: %{@id => entry}}
  end

  defp attrs(mode),
    do: %{
      contract_id: to_string(mode),
      settings_version: 1,
      settings: %{},
      secret_refs: %{},
      capabilities: [@cap]
    }

  test "a plugin read allows provisioning a new account but still blocks lock upgrades", %{
    account: account
  } do
    Plugins.with_candidate(catalog(:installation), fn ->
      assert {:ok, _} = Host.sync()

      assert {:ok, _} =
               Repo.transact(fn ->
                 :ok = Store.access(account)
                 fresh = account_fixture()
                 assert {:error, :invalid_state} = Store.exclusive(account)
                 Activation.resolve({:account, fresh.id}, @id, @cap)
               end)
    end)
  end

  test "sync provisions existing and future accounts, repairs projections and honors disable", %{
    admin: admin,
    owner: owner,
    account: account
  } do
    Plugins.with_candidate(catalog(:installation), fn ->
      assert {:ok, %{@id => :active}} = Host.sync()
      assert {:ok, first} = Activation.resolve(:installation, @id, @cap)
      assert {:ok, ref} = Activation.resolve({:account, account}, @id, @cap)
      assert {:ok, []} = Activation.list(owner)
      assert {:error, :not_found} = Activation.disable(owner, @id, 1)
      assert {:error, :unauthorized} = Host.disable(owner, @id, 1)
      assert {:ok, _} = Host.sync()
      assert {:ok, ^first} = Activation.resolve(:installation, @id, @cap)
      assert {:ok, ^ref} = Activation.resolve({:account, account}, @id, @cap)
      assert {:ok, _} = Activation.resolve({:account, account_fixture().id}, @id, @cap)
      Repo.delete!(Store.get(account, @id))
      assert {:error, :stale_binding} = Activation.check(ref, @cap)
      assert :ok = Projections.repair()
      assert {:ok, repaired} = Activation.resolve({:account, account}, @id, @cap)
      refute repaired == ref
      assert {:error, :stale} = Host.disable(admin, @id, 0)
      assert {:ok, %{revision: 2}} = Host.disable(admin, @id, 1)
      assert {:ok, %{@id => :disabled}} = Host.sync()
      assert {:error, :stale_binding} = Activation.check(first, @cap)
      assert {:ok, _} = Host.enable(admin, @id, attrs(:installation), 2)
      assert {:error, :stale_binding} = Activation.check(repaired, @cap)
      assert {:error, :stale_binding} = Activation.check(first, @cap)
    end)
  end

  test "mode changes discard approvals and managed assignment is private and account scoped", %{
    owner: owner,
    admin: admin,
    account: account
  } do
    ref =
      Plugins.with_candidate(catalog(:account), fn ->
        assert {:ok, _} = Host.sync()
        assert {:ok, _} = Activation.enable(owner, @id, attrs(:account), 0)
        assert {:ok, ref} = Activation.resolve({:account, account}, @id, @cap)
        ref
      end)

    Plugins.with_candidate(catalog(:managed), fn ->
      assert {:ok, _} = Host.sync()
      assert {:error, :stale_binding} = Activation.check(ref, @cap)
      assert {:error, :not_found} = Activation.get(owner, @id)
      assert {:error, :not_found} = Activation.enable(owner, @id, attrs(:managed), 2)
      assert %Binding{revision: 2, enabled: false, capabilities: []} = Store.get(account, @id)
      assert {:ok, _} = Host.assign(admin, account, @id, attrs(:managed), 2)
      assert {:ok, managed} = Activation.resolve({:account, account}, @id, @cap)
      assert {:error, :stale_binding} = Activation.resolve(:installation, @id, @cap)

      assert {:error, :stale_binding} =
               Activation.resolve({:account, account_fixture().id}, @id, @cap)

      assert {:ok, _} = Host.revoke(admin, account, @id, 3)
      assert {:error, :stale_binding} = Activation.check(managed, @cap)
    end)
  end

  test "managed changes require a live, non-impersonating superadmin session", ctx do
    Plugins.with_candidate(catalog(:managed), fn ->
      admin = ctx.admin

      for scope <- [%{admin | admin_api_key: %{}}, %{admin | impersonator: %{user: admin.user}}] do
        assert {:error, :unauthorized} = Host.assign(scope, ctx.account, @id, attrs(:managed), 0)
      end

      Repo.update!(Ecto.Changeset.change(admin.user, superadmin: false))
      assert {:error, :unauthorized} = Host.assign(admin, ctx.account, @id, attrs(:managed), 0)
    end)
  end

  test "managed updates rotate approval and suspended accounts only allow revocation", ctx do
    Plugins.with_candidate(catalog(:managed), fn ->
      assert {:ok, _} = Host.assign(ctx.admin, ctx.account, @id, attrs(:managed), 0)
      assert {:ok, ref} = Activation.resolve({:account, ctx.account}, @id, @cap)

      assert {:ok, _} =
               Host.update(ctx.admin, ctx.account, @id, %{attrs(:managed) | capabilities: []}, 1)

      assert {:error, :stale_binding} = Activation.check(ref, @cap)
      Repo.update!(Ecto.Changeset.change(ctx.owner.account, status: :suspended))
      assert {:error, :unavailable} = Host.update(ctx.admin, ctx.account, @id, attrs(:managed), 2)
      assert {:ok, _} = Host.revoke(ctx.admin, ctx.account, @id, 2)
      assert {:error, :unavailable} = Host.assign(ctx.admin, ctx.account, @id, attrs(:managed), 3)
    end)
  end

  def conflict?(account, _), do: account == Process.get(:conflict)

  test "repair skips conflicts, projects other accounts and retries after resolution", ctx do
    TestEnv.put_env_on_exit(:goodbase, Activation, rules: __MODULE__)
    Process.put(:conflict, ctx.account)
    other = account_fixture()

    candidate =
      put_in(catalog(:installation).activation[@id].overrides, %{@cap => "test.override"})

    Plugins.with_candidate(candidate, fn ->
      assert {:ok, _} = Host.sync()
      refute Store.get(ctx.account, @id).enabled
      assert Store.get(other.id, @id).enabled
      Process.delete(:conflict)
      assert :ok = Projections.repair()
      assert Store.get(ctx.account, @id).enabled
    end)
  end

  test "unrelated hooks tolerate an unknown installation during rollout", ctx do
    Plugins.with_candidate(catalog(:installation), fn -> assert {:ok, _} = Host.sync() end)

    Plugins.with_candidate(%Catalog{}, fn ->
      assert {:ok, []} = Activation.select(ctx.account, [], nil)

      assert {:error, {:unavailable, :catalog}} =
               Activation.select(ctx.account, [%{owner: {:plugin, @id}}], nil)
    end)
  end

  test "a stale node cannot issue fresh approvals after an authority change or removal", ctx do
    Plugins.with_candidate(catalog(:managed), fn -> Host.sync() end)

    Plugins.with_candidate(catalog(:account), fn ->
      assert {:ok, []} = Activation.list(ctx.owner)
      assert {:error, :not_found} = Activation.enable(ctx.owner, @id, attrs(:account), 0)
    end)

    Plugins.with_candidate(%Catalog{}, fn -> Host.sync() end)

    Plugins.with_candidate(catalog(:managed), fn ->
      assert {:error, :not_found} = Host.assign(ctx.admin, ctx.account, @id, attrs(:managed), 0)
    end)
  end

  test "first sync preserves an assignment already made under the admitted contract", ctx do
    Plugins.with_candidate(catalog(:managed), fn ->
      assert {:ok, _} = Host.assign(ctx.admin, ctx.account, @id, attrs(:managed), 0)
      assert {:ok, ref} = Activation.resolve({:account, ctx.account}, @id, @cap)
      assert {:ok, _} = Host.sync()
      assert {:ok, _} = Activation.check(ref, @cap)
    end)
  end

  def configuration(_), do: Process.get(:configuration)

  def fetch(target, @id, "credential", version, mode) do
    if target == Process.get(:owner) and version == "immutable-version" do
      if mode == :verify, do: {:ok, :verified}, else: {:ok, "resolved-value"}
    else
      {:error, :wrong_owner}
    end
  end

  test "installation credentials stay installation owned and managed references cannot cross accounts",
       %{admin: admin, account: account} do
    TestEnv.put_env_on_exit(:goodbase, Activation, secrets: __MODULE__)
    TestEnv.put_env_on_exit(:goodbase, Plugins, host_configuration: __MODULE__)
    refs = %{"credential" => {:replace, "immutable-version"}}
    Process.put(:configuration, %{attrs(:installation) | secret_refs: refs})
    Process.put(:owner, :installation)
    global = put_in(catalog(:installation).activation[@id].secret_slots, %{"credential" => true})

    Plugins.with_candidate(global, fn ->
      assert {:ok, %{@id => :active}} = Host.sync()
      projection = Store.get(account, @id)

      assert {:ok, %{"credential" => "resolved-value"}} =
               Settings.secrets(projection, projection.secret_refs, :resolve)

      refute Map.has_key?(Host.installation(@id), :secret_refs)
    end)

    managed = put_in(catalog(:managed).activation[@id].secret_slots, %{"credential" => true})

    Plugins.with_candidate(managed, fn ->
      assert {:ok, _} = Host.sync()
      row = Store.get(account, @id)
      assert row.secret_refs == %{}
      Process.put(:owner, account)
      attrs = %{attrs(:managed) | secret_refs: refs}
      assert {:ok, _} = Host.assign(admin, account, @id, attrs, row.revision)
      assert {:error, :secret_provider} = Host.assign(admin, account_fixture().id, @id, attrs, 0)
    end)
  end

  test "required settings block activation until the host provides a valid configuration" do
    TestEnv.put_env_on_exit(:goodbase, Plugins, host_configuration: __MODULE__)

    catalog =
      put_in(catalog(:installation).activation[@id].settings, %{
        "count" => %{type: :integer, required: true}
      })

    Plugins.with_candidate(catalog, fn ->
      Process.put(:configuration, :default)
      assert {:ok, %{@id => :blocked}} = Host.sync()
      assert {:error, :stale_binding} = Activation.resolve(:installation, @id, @cap)
      Process.put(:configuration, %{attrs(:installation) | settings: %{"count" => 3}})
      assert {:ok, %{@id => :active}} = Host.sync()
      assert {:ok, first} = Activation.resolve(:installation, @id, @cap)
      Process.put(:configuration, %{attrs(:installation) | settings: %{"count" => 4}})
      assert {:ok, _} = Host.sync()
      assert {:error, :stale_binding} = Activation.check(first, @cap)
    end)
  end

  test "providers activate first and cannot retire while an enabled plugin depends on them", %{
    admin: admin
  } do
    base = catalog(:installation)
    provider = "acme.source"

    catalog = %{
      base
      | order: [provider, @id],
        requires: %{@id => [provider], provider => []},
        dependents: %{provider => [@id], @id => []},
        by_id: Map.put(base.by_id, provider, %{base.by_id[@id] | id: provider}),
        activation: Map.put(base.activation, provider, base.activation[@id])
    }

    Plugins.with_candidate(catalog, fn ->
      assert {:ok, %{@id => :active, ^provider => :active}} = Host.sync()
      assert {:ok, _} = Activation.resolve(:installation, @id, @cap)
      assert {:error, :conflict} = Host.disable(admin, provider, 1)
      assert {:ok, _} = Host.disable(admin, @id, 1)
      assert {:ok, _} = Host.disable(admin, provider, 1)
      assert {:error, :unavailable} = Host.enable(admin, @id, attrs(:installation), 2)
    end)
  end

  def enabled?, do: true
  def mode, do: :sync
  def deliver(_), do: {:error, :failed}

  test "an audit failure rolls back the host revision and all projections", %{
    admin: admin,
    account: account
  } do
    Plugins.with_candidate(catalog(:installation), fn ->
      assert {:ok, _} = Host.sync()
      assert {:ok, ref} = Activation.resolve({:account, account}, @id, @cap)
      TestEnv.put_env_on_exit(:goodbase, GoodBase.Audit, sinks: [__MODULE__])
      assert {:error, :unavailable} = Host.disable(admin, @id, 1)
      assert Host.installation(@id).revision == 1
      assert {:ok, ^ref} = Activation.resolve({:account, account}, @id, @cap)
    end)
  end

  @tag connections: true
  test "disable waits for a local transaction and creation waits for the new policy", %{
    admin: admin
  } do
    candidate = catalog(:installation)

    Plugins.with_candidate(candidate, fn ->
      assert {:ok, _} = Host.enable(admin, @id, attrs(:installation), 0)
      assert {:ok, ref} = Activation.resolve(:installation, @id, @cap)
      wait_for_local_commit(candidate, ref, fn -> Host.disable(admin, @id, 1) end)
      assert {:error, :stale_binding} = Activation.check(ref, @cap)
      assert {:ok, _} = Host.enable(admin, @id, attrs(:installation), 2)
      creation_waits(candidate, admin)
    end)
  end

  defp creation_waits(candidate, admin) do
    parent = self()

    retiring =
      Task.async(fn ->
        Plugins.with_candidate(candidate, fn -> locked_disable(parent, admin) end)
      end)

    assert_receive :retiring, 5000
    creating = Task.async(fn -> Plugins.with_candidate(candidate, &account_fixture/0) end)
    assert Task.yield(creating, 150) == nil
    send(retiring.pid, :commit)
    assert {:ok, _} = Task.await(retiring)
    account = Task.await(creating)
    on_exit(fn -> Repo.delete!(account) end)
    refute Store.get(account.id, @id).enabled
  end

  defp locked_disable(parent, admin) do
    Repo.transact(fn ->
      assert {:ok, _} = Host.disable(admin, @id, 3)
      send(parent, :retiring)

      receive do
        :commit -> {:ok, :done}
      end
    end)
  end

  @tag connections: true
  test "revocation waits for a managed local write", %{admin: admin, account: account} do
    candidate = catalog(:managed)

    Plugins.with_candidate(candidate, fn ->
      assert {:ok, _} = Host.assign(admin, account, @id, attrs(:managed), 0)
      assert {:ok, ref} = Activation.resolve({:account, account}, @id, @cap)
      wait_for_local_commit(candidate, ref, fn -> Host.revoke(admin, account, @id, 1) end)
      assert {:error, :stale_binding} = Activation.check(ref, @cap)
    end)
  end

  defp wait_for_local_commit(candidate, ref, change) do
    parent = self()

    worker =
      Task.async(fn -> Plugins.with_candidate(candidate, fn -> local_write(ref, parent) end) end)

    assert_receive :writing, 5000
    retiring = Task.async(fn -> Plugins.with_candidate(candidate, change) end)
    assert Task.yield(retiring, 150) == nil
    reader = Task.async(fn -> Repo.transact(fn -> {:ok, Store.installation_lock()} end) end)
    assert {:ok, :ok} = Task.await(reader, 1000)
    send(worker.pid, :commit)
    assert {:ok, :done} = Task.await(worker)
    assert {:ok, _} = Task.await(retiring)
  end

  defp local_write(ref, parent) do
    Repo.transact(fn ->
      assert {:ok, _} = Activation.check(ref, @cap)
      send(parent, :writing)

      receive do
        :commit -> {:ok, :done}
      end
    end)
  end

  test "a failed configuration callback cannot expand an explicit approval on recovery" do
    TestEnv.put_env_on_exit(:goodbase, Plugins, host_configuration: __MODULE__)

    Plugins.with_candidate(catalog(:installation), fn ->
      Process.put(:configuration, %{attrs(:installation) | capabilities: []})
      assert {:ok, %{@id => :active}} = Host.sync()
      Process.put(:configuration, nil)
      assert {:ok, %{@id => :interrupted}} = Host.sync()
      Process.put(:configuration, :default)
      assert {:ok, %{@id => :active}} = Host.sync()
      assert {:error, :stale_binding} = Activation.resolve(:installation, @id, @cap)
    end)
  end
end
