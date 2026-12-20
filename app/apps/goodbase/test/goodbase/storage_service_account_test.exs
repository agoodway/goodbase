defmodule GoodBase.StorageServiceAccountTest do
  # Exercises Settings overrides, MemoryStore, and Mimic on ExAws.
  use GoodBase.DataCase, async: false
  use Mimic

  import Ecto.Query
  import GoodBase.{AccountsFixtures, AuthorizationFixtures}

  alias GoodBase.{Audit, Credentials, Repo, ServiceAccounts, Settings, Storage, TestEnv}
  alias GoodBase.ServiceAccounts.Credentials, as: ServiceCredentials
  alias GoodBase.Settings.Cache, as: SettingsCache
  alias GoodBase.Storage.{MemoryStore, StoredFile}

  defmodule Open do
    use GoodBase.Storage.Uploader
    @impl true
    def key, do: "open"
    @impl true
    def permission, do: nil
    @impl true
    def read_permission, do: nil
  end

  defmodule Accepting do
    use GoodBase.Storage.Uploader
    @impl true
    def key, do: "accepting"
    @impl true
    def permission, do: nil
    @impl true
    def read_permission, do: nil
    @impl true
    def service_account_upload?, do: true
    @impl true
    def service_account_read?, do: true
  end

  @file_input %{binary: "bytes", filename: "note.txt", content_type: "text/plain"}

  setup do
    MemoryStore.reset()
    configure(Storage, uploaders: [Open, Accepting])

    on_exit(fn ->
      MemoryStore.reset()

      for key <- ~w(storage:provider storage:bucket storage:direct_uploads),
          do: SettingsCache.delete(key)
    end)

    %{account: account, user: user} = member_with_template_role("owner")

    service =
      service_account_fixture(account,
        permissions: ["files:view", "files:upload", "files:delete"]
      )

    %{
      account: account,
      user: user,
      owner: account_scope_fixture(user, account),
      service: service,
      scope: scope(service)
    }
  end

  defp configure(key, entries) do
    current = Application.get_env(:goodbase, key, [])
    TestEnv.put_env_on_exit(:goodbase, key, Keyword.merge(current, entries))
  end

  defp scope(service) do
    token = service_account_api_key_fixture(service)
    {:ok, auth} = Credentials.authenticate_bearer(token, channel: :api)
    auth.scope
  end

  defp revoke(ctx) do
    {:ok, _} =
      ServiceCredentials.revoke_credential(
        ctx.owner,
        ctx.service.id,
        ctx.scope.service_credential.id
      )
  end

  describe "upload_file/4" do
    test "names the service account as the uploader and in the audit log", ctx do
      TestEnv.put_env_on_exit(:goodbase, Audit,
        api_key: "test",
        base_url: "https://goodaudit.test"
      )

      assert {:ok, file} = Storage.upload_file(ctx.scope, "general", @file_input)
      assert file.account_id == ctx.account.id
      assert file.uploaded_by_service_account_id == ctx.service.id
      assert file.uploaded_by_id == nil

      assert [entry] =
               Repo.all(
                 from r in "runs",
                   prefix: "pgflow",
                   where: r.flow_slug == "audit_deliver",
                   select: r.input
               )
               |> Enum.map(& &1["entry"])
               |> Enum.filter(&(&1["action"] == "file.uploaded"))

      assert entry["actor_id"] == "service:" <> ctx.service.id

      assert entry["metadata"]["credential"] == %{
               "kind" => "api_key",
               "id" => ctx.scope.service_credential.id
             }
    end

    test "needs the uploader's permission", ctx do
      reader = scope(service_account_fixture(ctx.account, permissions: ["files:view"]))
      assert {:error, :unauthorized} = Storage.upload_file(reader, "general", @file_input)
    end

    test "is refused once the credential is revoked", ctx do
      revoke(ctx)
      assert {:error, :unauthorized} = Storage.upload_file(ctx.scope, "general", @file_input)
      assert {:error, :unauthorized} = Storage.upload_file(ctx.scope, "accepting", @file_input)
      assert Repo.aggregate(StoredFile, :count) == 0
    end
  end

  describe "an uploader without a permission" do
    test "refuses a service account but still takes any member", ctx do
      assert {:error, :unauthorized} = Storage.upload_file(ctx.scope, "open", @file_input)

      assert {:ok, file} = Storage.upload_file(ctx.owner, "open", @file_input)
      assert file.uploaded_by_id == ctx.user.id
      assert {:error, _} = Storage.url(ctx.scope, file)
      assert {:ok, _} = Storage.url(ctx.owner, file)
    end

    test "takes one when it says so", ctx do
      assert {:ok, file} = Storage.upload_file(ctx.scope, "accepting", @file_input)
      assert file.uploaded_by_service_account_id == ctx.service.id
      assert {:ok, _} = Storage.url(ctx.scope, file)
      revoke(ctx)
      assert {:error, _} = Storage.url(ctx.scope, file)
    end
  end

  describe "direct uploads" do
    setup ctx do
      configure(Storage,
        use_memory_backend: false,
        access_key_id: "ak_test_key",
        secret_access_key: "test_secret",
        r2_account_id: "r2acct99"
      )

      :ok = Settings.put("storage:provider", "r2", ctx.owner)
      :ok = Settings.put("storage:bucket", "acme-uploads", ctx.owner)
      :ok = Settings.put("storage:direct_uploads", true, ctx.owner)

      stub(ExAws, :request, fn %{http_method: :head}, _ ->
        {:ok,
         %{
           status_code: 200,
           headers: [{"Content-Length", "5"}, {"Content-Type", "text/plain"}]
         }}
      end)

      :ok
    end

    defp prepare(scope) do
      {:ok, pending, _} =
        Storage.prepare_upload(scope, "general", %{
          filename: "note.txt",
          content_type: "text/plain",
          byte_size: 5
        })

      pending
    end

    test "are confirmed only by the service account that started them", ctx do
      pending = prepare(ctx.scope)
      assert pending.uploaded_by_service_account_id == ctx.service.id

      other = scope(service_account_fixture(ctx.account, permissions: ["files:upload"]))
      assert {:error, _} = Storage.confirm_upload(other, pending.id)
      assert {:error, _} = Storage.confirm_upload(ctx.owner, pending.id)

      assert {:ok, %{status: "ready"}} = Storage.confirm_upload(ctx.scope, pending.id)
    end

    test "need the uploader to accept service accounts when it has no permission", ctx do
      attrs = %{filename: "note.txt", content_type: "text/plain", byte_size: 5}
      assert {:error, :unauthorized} = Storage.prepare_upload(ctx.scope, "open", attrs)
      assert {:ok, pending, _} = Storage.prepare_upload(ctx.scope, "accepting", attrs)
      assert {:ok, %{status: "ready"}} = Storage.confirm_upload(ctx.scope, pending.id)
    end

    test "a service account cannot confirm or cancel a person's upload", ctx do
      pending = prepare(ctx.owner)
      assert {:error, _} = Storage.confirm_upload(ctx.scope, pending.id)
      Storage.cancel_pending_upload(ctx.scope, pending.id)
      assert {:ok, %{status: "ready"}} = Storage.confirm_upload(ctx.owner, pending.id)
    end
  end

  describe "delete_file/2" do
    test "needs files:delete for its own file and files:manage for any other", ctx do
      {:ok, own} = Storage.upload_file(ctx.scope, "general", @file_input)
      {:ok, persons} = Storage.upload_file(ctx.owner, "general", @file_input)
      other = service_account_fixture(ctx.account, permissions: ["files:upload", "files:delete"])
      {:ok, others} = Storage.upload_file(scope(other), "general", @file_input)

      assert {:error, :unauthorized} = Storage.delete_file(ctx.scope, persons)
      assert {:error, :unauthorized} = Storage.delete_file(ctx.scope, others)
      assert {:ok, _} = Storage.delete_file(ctx.scope, own)
      assert {:ok, _} = Storage.delete_file(ctx.owner, others)
    end

    test "files:manage reaches every file of the account and no other account", ctx do
      configure(ServiceAccounts,
        external_permissions: ["files:manage"]
      )

      manager = scope(service_account_fixture(ctx.account, permissions: ["files:manage"]))
      {:ok, file} = Storage.upload_file(ctx.owner, "general", @file_input)
      assert {:ok, _} = Storage.delete_file(manager, file)

      foreign = member_with_template_role("owner")

      {:ok, theirs} =
        foreign.user
        |> account_scope_fixture(foreign.account)
        |> Storage.upload_file("general", @file_input)

      assert {:error, _} = Storage.delete_file(manager, theirs)
      assert {:error, :not_found} = Storage.get_file(ctx.scope, theirs.id)
    end

    test "a file with no uploader is nobody's own", ctx do
      {:ok, file} =
        Storage.upload_unscoped_file("general", @file_input, account_id: ctx.account.id)

      assert {:error, :unauthorized} = Storage.delete_file(ctx.scope, file)
    end
  end

  test "deleting the service account keeps its files in the account", ctx do
    {:ok, file} = Storage.upload_file(ctx.scope, "general", @file_input)
    Repo.delete!(ctx.service)
    file = Repo.reload!(file)
    assert file.uploaded_by_service_account_id == nil
    assert file.account_id == ctx.account.id
  end

  test "a file cannot have two uploaders", ctx do
    {:ok, file} = Storage.upload_file(ctx.scope, "general", @file_input)

    assert_raise Postgrex.Error, ~r/stored_files_single_uploader/, fn ->
      Repo.update_all(from(f in StoredFile, where: f.id == ^file.id),
        set: [uploaded_by_id: ctx.user.id]
      )
    end
  end
end
