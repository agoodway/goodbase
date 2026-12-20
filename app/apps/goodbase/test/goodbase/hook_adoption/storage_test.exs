defmodule GoodBase.HookAdoption.StorageTest do
  use GoodBase.DataCase, async: false
  use Mimic

  import GoodBase.AccountsFixtures
  import GoodBase.AuthorizationFixtures
  alias GoodBase.{Hooks, Repo, Settings, Storage, TestEnv}
  alias GoodBase.Hooks.{Handler, Runtime}
  alias GoodBase.Storage.{Lifecycle, MemoryStore, StoredFile}

  @upload %{binary: "test", filename: "sample.txt", content_type: "text/plain"}
  @direct %{filename: "sample.txt", content_type: "text/plain", byte_size: 4}

  defmodule Guard do
    @behaviour Lifecycle
    def before_upload(scope, uploader, attrs) do
      send(self(), {:before, scope, uploader.key(), attrs})
      Process.get(:guard, :ok)
    end
  end

  defmodule Recorder do
    @behaviour Lifecycle
    def after_confirm(scope, file), do: record(scope, file)
    def after_delete(scope, file), do: record(scope, file)

    defp record(scope, file) do
      send(
        self(),
        {:saved, scope, Repo.get!(StoredFile, file.id).status, Repo.managed_transaction?()}
      )

      if Process.get(:fail), do: raise("legacy failure")
      :ok
    end
  end

  setup do
    MemoryStore.reset()

    on_exit(fn ->
      MemoryStore.reset()

      for key <- ~w(storage:provider storage:bucket storage:direct_uploads),
          do: Settings.Cache.delete(key)
    end)

    TestEnv.put_env_on_exit(:goodbase, :extra_storage_hooks, first: Guard, disabled: false)
    TestEnv.put_env_on_exit(:goodbase, Storage, Application.get_env(:goodbase, Storage, []))
    TestEnv.merge_keyword_env(:goodbase, Storage, hooks: [Recorder, Guard])
    account = account_fixture()
    user = user_fixture()
    account_user_fixture(user, account, :owner)
    %{scope: account_scope_fixture(user, account)}
  end

  defp remote(scope) do
    TestEnv.merge_keyword_env(:goodbase, Storage,
      use_memory_backend: false,
      access_key_id: "test",
      secret_access_key: "secret",
      r2_account_id: "r2acct99"
    )

    :ok = Settings.put("storage:provider", "r2", scope)
    :ok = Settings.put("storage:bucket", "acme-uploads", scope)
    :ok = Settings.put("storage:direct_uploads", true, scope)
  end

  test "optional callbacks preserve duplicates and nil scope" do
    assert :ok = Lifecycle.validate!()
    assert {:ok, _} = Storage.upload_unscoped_file("general", @upload)
    assert_received {:before, nil, "general", @direct}
    assert_received {:before, nil, "general", @direct}
    assert_received {:saved, nil, "ready", true}
  end

  test "first veto stops both upload paths before storage", %{scope: scope} do
    Process.put(:guard, {:error, :quota})
    assert {:error, :quota} = Storage.upload_file(scope, "general", @upload)
    assert MemoryStore.keys() == []
    remote(scope)
    assert {:error, :quota} = Storage.prepare_upload(scope, "general", @direct)
    assert_received {:before, ^scope, "general", @direct}
    assert_received {:before, ^scope, "general", @direct}
    refute_received {:before, _, _, _}
    refute Repo.exists?(StoredFile)
  end

  test "legacy exception rolls back server insert, not the object", %{scope: scope} do
    Process.put(:fail, true)

    assert_raise RuntimeError, "legacy failure", fn ->
      Storage.upload_file(scope, "general", @upload)
    end

    assert_received {:saved, ^scope, "ready", true}
    refute Repo.exists?(StoredFile)
    assert [_] = MemoryStore.keys()
  end

  defmodule AppProvider do
    @behaviour Hooks.Provider
    @behaviour Hooks.Callback
    def handlers do
      for d <- Lifecycle.hooks() do
        %Handler{
          key: d.key,
          version: 1,
          kind: d.kind,
          callback: __MODULE__,
          id: "app",
          priority: 0
        }
      end
    end

    def call(inv, data) do
      send(self(), {:native, inv.key, inv.context.account_id, data, Repo.managed_transaction?()})

      case Process.get(inv.kind, :ok) do
        :raise -> raise "app failure"
        result -> result
      end
    end
  end

  defp install(opts \\ [providers: [AppProvider]]) do
    previous = Hooks.runtime()
    rt = Runtime.build!([sources: [Lifecycle]] ++ opts)
    on_exit(fn -> :persistent_term.put(Hooks, previous) end)
    :persistent_term.put(Hooks, rt)
    rt
  end

  test "rejects both logical and implementation overlaps before invocation", %{scope: scope} do
    for {id, legacy} <- [
          {"storage.before_upload.slot_0", []},
          {"duplicate", [{Guard, :before_upload}]}
        ] do
      Process.put(:handlers, [
        %Handler{
          key: "storage.account.before_upload",
          version: 1,
          kind: :check,
          callback: AppProvider,
          id: id,
          legacy: legacy
        }
      ])

      old = Hooks.runtime()
      TestEnv.put_env_on_exit(:goodbase, Hooks, providers: [GoodBase.HooksFixtures.Domain])
      assert_raise ArgumentError, ~r/overlaps storage/, &Hooks.validate!/0
      assert Hooks.runtime() == old

      rt = install(providers: [GoodBase.HooksFixtures.Domain])

      assert_raise ArgumentError, ~r/Domain .*slot 0.*Guard.before_upload/, fn ->
        Lifecycle.validate_overlap!(rt)
      end

      assert_raise ArgumentError, ~r/overlaps storage/, fn ->
        Storage.upload_file(scope, "general", @upload)
      end
    end

    refute_received {:before, _, _, _}
    assert MemoryStore.keys() == []
  end

  test "malformed legacy registrations retain their validation error" do
    TestEnv.merge_keyword_env(:goodbase, Storage, hooks: [String])
    assert_raise ArgumentError, "invalid storage hook String", &Lifecycle.validate!/0
  end

  test "app veto follows legacy and prevents reservations and server writes", %{scope: scope} do
    install()
    Process.put(:check, {:error, :blocked})
    assert {:error, :blocked} = Storage.upload_file(scope, "general", @upload)
    assert MemoryStore.keys() == []
    remote(scope)
    assert {:error, :blocked} = Storage.prepare_upload(scope, "general", @direct)
    refute Repo.exists?(StoredFile)
    {:messages, messages} = Process.info(self(), :messages)
    trace = for m <- messages, is_tuple(m), elem(m, 0) in [:before, :native], do: elem(m, 0)
    assert trace == [:before, :before, :native, :before, :before, :native]
    account_id = scope.account.id
    assert_received {:native, "storage.account.before_upload", ^account_id, data, false}
    assert data == %{"uploader" => "general", "byte_size" => 4}
  end

  test "anonymous uploads use installation handlers only", %{scope: scope} do
    install()
    assert {:ok, file} = Storage.upload_unscoped_file("general", @upload)
    assert_received {:native, "storage.installation.before_upload", nil, _, false}
    assert_received {:native, "storage.installation.after_confirm", nil, data, true}
    assert data == %{"file_id" => file.id, "uploader" => "general"}

    assert {:ok, _} =
             Storage.upload_unscoped_file("general", @upload, account_id: scope.account.id)

    refute_received {:native, _, _, _, _}
  end

  test "direct confirm exception leaves reservation pending", %{scope: scope} do
    install()
    remote(scope)
    assert {:ok, file, _} = Storage.prepare_upload(scope, "general", @direct)

    expect(ExAws, :request, fn %ExAws.Operation.S3{http_method: :head}, _ ->
      {:ok,
       %{status_code: 200, headers: [{"Content-Length", "4"}, {"Content-Type", "text/plain"}]}}
    end)

    Process.put(:action, :raise)
    assert_raise RuntimeError, "app failure", fn -> Storage.confirm_upload(scope, file.id) end
    assert_received {:saved, ^scope, "ready", true}
    assert_received {:native, "storage.account.after_confirm", _, _, true}
    assert Repo.reload!(file).status == "pending"
  end

  test "server confirm and delete actions share the write transaction", %{scope: scope} do
    install()
    assert {:ok, file} = Storage.upload_file(scope, "general", @upload)
    id = file.id
    assert_received {:native, "storage.account.after_confirm", _, %{"file_id" => ^id}, true}
    Process.put(:action, {:error, :held})
    assert {:error, :held} = Storage.delete_file(scope, file)
    assert_received {:saved, ^scope, "deleted", true}
    assert_received {:native, "storage.account.after_delete", _, %{"file_id" => ^id}, true}
    assert Repo.reload!(file).status == "ready"
    Process.put(:fail, true)
    assert_raise RuntimeError, "legacy failure", fn -> Storage.delete_file(scope, file) end
    refute_received {:native, "storage.account.after_delete", _, _, _}
    assert Repo.reload!(file).status == "ready"
  end

  test "plugin eligibility changes without rebuilding the runtime", %{scope: scope} do
    alias GoodBase.HooksFixtures.{FakeActivation, FakeAdmission}

    plugin = %Handler{
      owner: {:plugin, "quota"},
      key: "storage.account.before_upload",
      version: 1,
      kind: :check,
      callback: AppProvider,
      id: "limit"
    }

    install(admission: {FakeAdmission, [plugin]}, activation: {FakeActivation, self()})
    Process.put(:check, {:error, :limit})
    FakeActivation.enable(scope.account.id, "quota", ["limit"])
    assert {:error, :limit} = Storage.upload_file(scope, "general", @upload)
    assert MemoryStore.keys() == []
    FakeActivation.disable(scope.account.id, "quota")
    assert {:ok, _} = Storage.upload_file(scope, "general", @upload)
  end

  test "empty legacy lists allow app actions and repeated delete does not replay", %{scope: scope} do
    TestEnv.put_env_on_exit(:goodbase, :extra_storage_hooks, [])
    TestEnv.merge_keyword_env(:goodbase, Storage, hooks: [])
    install()
    assert :ok = Lifecycle.run(:before_upload, [nil, Storage.Uploaders.General, @direct])
    refute_received {:native, _, _, _, _}
    assert {:ok, file} = Storage.upload_file(scope, "general", @upload)
    assert {:ok, deleted} = Storage.delete_file(scope, file)
    assert {:ok, ^deleted} = Storage.delete_file(scope, deleted)
    assert_received {:native, "storage.account.after_delete", _, _, true}
    refute_received {:native, "storage.account.after_delete", _, _, _}
    refute_received {:before, _, _, _}
  end

  test "inconsistent membership cannot bypass a registered guard", %{scope: scope} do
    install()
    stale = put_in(scope.account_user.account_id, Ecto.UUID.generate())

    assert {:error, %Hooks.Error{code: :invalid_context}} =
             Lifecycle.check_upload(stale, scope.account.id, Storage.Uploaders.General, @direct)

    refute_received {:native, _, _, _, _}
  end
end
