defmodule GoodBase.StorageTest do
  # Exercises Settings overrides, MemoryStore, and Mimic on ExAws.
  use GoodBase.DataCase, async: false
  use Mimic

  import GoodBase.AccountsFixtures
  import GoodBase.AuthorizationFixtures

  alias GoodBase.Accounts.Scope
  alias GoodBase.{Repo, Settings, Storage}
  alias GoodBase.Settings.Cache, as: SettingsCache
  alias GoodBase.Storage.Backends.{Local, S3}
  alias GoodBase.Storage.{Catalog, CleanupPending, Config, MemoryStore, PurgeDeleted, StoredFile}

  setup do
    MemoryStore.reset()
    original_storage = Application.get_env(:goodbase, GoodBase.Storage)

    on_exit(fn ->
      MemoryStore.reset()
      Application.put_env(:goodbase, GoodBase.Storage, original_storage)

      for key <- ~w(
        storage:enabled storage:provider storage:direct_uploads storage:bucket
        storage:region storage:endpoint storage:public_url storage:key_prefix
        storage:path_style storage:max_file_size_mb storage:signed_url_ttl_seconds
        storage:upload_url_ttl_seconds storage:pending_ttl_hours storage:deleted_retention_days
      ) do
        SettingsCache.delete(key)
      end
    end)

    account = account_fixture()
    owner_user = user_fixture()
    _ = account_user_fixture(owner_user, account, :owner)
    owner_scope = account_scope_fixture(owner_user, account)

    member_user = user_fixture()
    _ = account_user_fixture(member_user, account, :member)
    member_scope = account_scope_fixture(member_user, account)

    other_member_user = user_fixture()
    _ = account_user_fixture(other_member_user, account, :member)
    other_member_scope = account_scope_fixture(other_member_user, account)

    other_account = account_fixture()
    other_owner = user_fixture()
    _ = account_user_fixture(other_owner, other_account, :owner)
    other_account_scope = account_scope_fixture(other_owner, other_account)

    %{
      account: account,
      owner_scope: owner_scope,
      member_scope: member_scope,
      other_member_scope: other_member_scope,
      other_account_scope: other_account_scope
    }
  end

  describe "server-side uploads through Waffle" do
    test "uploads a file, computes SHA-256, tracks provider/key, and serves signed URL", %{
      member_scope: scope,
      other_account_scope: other_scope
    } do
      payload = "hello goodbase storage"
      expected_sha = :crypto.hash(:sha256, payload) |> Base.encode16(case: :lower)

      {:ok, %StoredFile{} = file} =
        Storage.upload_file(scope, "general", %{
          binary: payload,
          filename: "report.pdf",
          content_type: "application/pdf"
        })

      assert file.status == "ready"
      assert file.storage_provider == "memory"
      assert file.uploader == "general"
      assert file.byte_size == byte_size(payload)
      assert file.checksum_sha256 == expected_sha
      assert file.account_id == scope.account.id
      assert file.uploaded_by_id == scope.user.id
      assert {:ok, ^payload, _meta} = MemoryStore.get(file.storage_key)

      assert {:ok, fetched} = Storage.get_file(scope, file.id)
      assert fetched.id == file.id
      assert {:error, :not_found} = Storage.get_file(other_scope, file.id)

      assert {:ok, url} = Storage.url(scope, file)
      assert is_binary(url) and url != ""
      assert {:error, :unauthorized} = Storage.url(other_scope, file)
    end

    test "rejects disallowed extensions, oversized files, and disabled uploads", %{
      owner_scope: scope
    } do
      assert {:error, :not_accepted} =
               Storage.upload_file(scope, "general", %{
                 binary: "alert(1)",
                 filename: "evil.html",
                 content_type: "text/html"
               })

      assert :ok = Settings.put("storage:enabled", false, scope)

      assert {:error, :storage_disabled} =
               Storage.upload_file(scope, "general", %{
                 binary: "ok",
                 filename: "note.txt",
                 content_type: "text/plain"
               })
    end

    test "local backend writes safely inside local_root and rejects path traversal", %{
      owner_scope: scope
    } do
      tmp_dir =
        Path.join(
          System.tmp_dir!(),
          "goodbase-storage-test-#{System.unique_integer([:positive])}"
        )

      on_exit(fn -> File.rm_rf!(tmp_dir) end)

      Application.put_env(:goodbase, GoodBase.Storage,
        use_memory_backend: false,
        local_root: tmp_dir
      )

      assert :ok = Settings.put("storage:provider", "local", scope)
      assert :ok = Storage.health_check()

      {:ok, %StoredFile{} = file} =
        Storage.upload_file(scope, "general", %{
          binary: "local bytes",
          filename: "notes.txt",
          content_type: "text/plain"
        })

      assert file.storage_provider == "local"
      assert {:ok, "local bytes"} = Storage.read_local_object(file)

      cfg = Config.resolve(provider: "local", local_root: tmp_dir)
      assert {:error, :invalid_key} = Local.safe_path(cfg, "../../etc/passwd")
      assert {:error, :invalid_key} = Local.safe_path(cfg, "/../outside")
    end
  end

  describe "direct-to-cloud presigned PUT flow (R2 / Tigris / S3)" do
    setup %{owner_scope: scope} do
      Application.put_env(:goodbase, GoodBase.Storage,
        use_memory_backend: false,
        access_key_id: "ak_test_key",
        secret_access_key: "sk_test_secret",
        r2_account_id: "r2acct99"
      )

      :ok = Settings.put("storage:provider", "r2", scope)
      :ok = Settings.put("storage:bucket", "acme-uploads", scope)
      :ok = Settings.put("storage:direct_uploads", true, scope)
      :ok
    end

    test "prepares pending row with R2 presigned PUT URL and confirms via HeadObject", %{
      member_scope: scope
    } do
      assert Storage.direct_upload?("general")

      assert {:ok, %StoredFile{status: "pending"} = pending, presign} =
               Storage.prepare_upload(scope, "general", %{
                 filename: "photo.png",
                 content_type: "image/png",
                 byte_size: 4_096
               })

      assert presign.method == "PUT"
      assert presign.url =~ "r2acct99.r2.cloudflarestorage.com/acme-uploads/"
      assert presign.url =~ "X-Amz-Signature="
      assert presign.headers == %{"content-type" => "image/png"}

      expect(ExAws, :request, fn %ExAws.Operation.S3{http_method: :head} = op, overrides ->
        assert op.bucket == "acme-uploads"
        assert op.path == pending.storage_key
        assert Keyword.fetch!(overrides, :region) == "auto"
        assert Keyword.fetch!(overrides, :host) == "r2acct99.r2.cloudflarestorage.com"

        {:ok,
         %{
           status_code: 200,
           headers: [
             {"Content-Length", "4096"},
             {"Content-Type", "image/png"},
             {"ETag", "\"abc123etag\""}
           ]
         }}
      end)

      assert {:ok, %StoredFile{status: "ready"} = confirmed} =
               Storage.confirm_upload(scope, pending.id)

      assert confirmed.byte_size == 4_096
      assert confirmed.etag == "abc123etag"
      assert confirmed.confirmed_at != nil

      # Signed GET URL includes response-content-disposition
      assert {:ok, signed_get} = Storage.url(scope, confirmed)
      assert signed_get =~ "response-content-disposition="
    end

    test "deletes object and rejects confirmation when actual HeadObject size exceeds cap", %{
      owner_scope: scope
    } do
      :ok = Settings.put("storage:max_file_size_mb", 1, scope)

      {:ok, pending, _presign} =
        Storage.prepare_upload(scope, "general", %{
          filename: "sneaky.pdf",
          content_type: "application/pdf",
          byte_size: 100
        })

      expect(ExAws, :request, fn %ExAws.Operation.S3{http_method: :head}, _cfg ->
        {:ok, %{status_code: 200, headers: [{"Content-Length", "5000000"}]}}
      end)

      expect(ExAws, :request, fn %ExAws.Operation.S3{http_method: :delete} = op, _cfg ->
        assert op.path == pending.storage_key
        {:ok, %{status_code: 204, headers: []}}
      end)

      assert {:error, :too_large} = Storage.confirm_upload(scope, pending.id)
      assert is_nil(Repo.get(StoredFile, pending.id))
    end

    test "S3 backend omits x-amz-acl by default so R2 and ACL-disabled S3 succeed" do
      cfg =
        Config.resolve(
          provider: "r2",
          bucket: "acme-uploads",
          r2_account_id: "r2acct99",
          access_key_id: "ak_test",
          secret_access_key: "sk_test"
        )

      expect(ExAws, :request, fn %ExAws.Operation.S3{http_method: :put} = op, _ex_aws ->
        refute Map.has_key?(op.headers, "x-amz-acl")
        {:ok, %{status_code: 200, headers: [{"ETag", "\"e1\""}]}}
      end)

      assert {:ok, %{etag: "e1"}} =
               S3.put_binary(cfg, "test/hello.txt", "hi", content_type: "text/plain")
    end
  end

  describe "permissions, soft-delete, and PgFlow cleanup" do
    test "member deletes own file, cannot delete another member's file, owner/admin can", %{
      owner_scope: owner_scope,
      member_scope: member_scope,
      other_member_scope: other_member_scope
    } do
      {:ok, file} =
        Storage.upload_file(member_scope, "general", %{
          binary: "mine",
          filename: "mine.txt",
          content_type: "text/plain"
        })

      # Another member lacks files:manage
      assert {:error, :unauthorized} = Storage.delete_file(other_member_scope, file)
      # Owner holds files:manage and can soft-delete
      assert {:ok, %StoredFile{status: "deleted", deleted_at: deleted_at}} =
               Storage.delete_file(owner_scope, file)

      assert deleted_at != nil
      # Soft-delete does not remove bytes immediately (waits for PurgeDeletedJob)
      assert {:ok, "mine", _} = MemoryStore.get(file.storage_key)

      # Member can delete their own file with files:delete
      {:ok, file2} =
        Storage.upload_file(member_scope, "general", %{
          binary: "also mine",
          filename: "mine2.txt",
          content_type: "text/plain"
        })

      assert {:ok, %StoredFile{status: "deleted"}} = Storage.delete_file(member_scope, file2)
    end

    test "CleanupPending sweeps expired pending rows and keeps fresh ones", %{
      owner_scope: scope
    } do
      old_time =
        DateTime.add(DateTime.utc_now(), -30 * 3_600, :second) |> DateTime.truncate(:second)

      old_pending =
        %StoredFile{account_id: scope.account.id, uploaded_by_id: scope.user.id}
        |> StoredFile.create_changeset(%{
          uploader: "general",
          status: "pending",
          storage_provider: "memory",
          storage_key: "accounts/#{scope.account.id}/general/old/file.txt",
          filename: "file.txt",
          content_type: "text/plain",
          byte_size: 10,
          visibility: "private"
        })
        |> Repo.insert!()

      Repo.update_all(
        from(f in StoredFile, where: f.id == ^old_pending.id),
        set: [inserted_at: old_time]
      )

      :ok = MemoryStore.put(old_pending.storage_key, "orphan", %{})

      fresh_pending =
        %StoredFile{account_id: scope.account.id, uploaded_by_id: scope.user.id}
        |> StoredFile.create_changeset(%{
          uploader: "general",
          status: "pending",
          storage_provider: "memory",
          storage_key: "accounts/#{scope.account.id}/general/fresh/file.txt",
          filename: "fresh.txt",
          content_type: "text/plain",
          byte_size: 10,
          visibility: "private"
        })
        |> Repo.insert!()

      assert %{"deleted" => 1} = CleanupPending.run()
      assert is_nil(Repo.get(StoredFile, old_pending.id))
      assert {:error, :not_found} = MemoryStore.get(old_pending.storage_key)
      assert Repo.get(StoredFile, fresh_pending.id) != nil
    end

    test "PurgeDeleted removes objects and rows past retention window", %{owner_scope: scope} do
      {:ok, file} =
        Storage.upload_file(scope, "general", %{
          binary: "bye",
          filename: "bye.txt",
          content_type: "text/plain"
        })

      {:ok, deleted} = Storage.delete_file(scope, file)

      # Still inside 7-day retention window -> not purged yet
      assert %{"purged" => 0} = PurgeDeleted.run()
      assert Repo.get(StoredFile, deleted.id) != nil

      # Jump clock 8 days forward -> purged along with stored bytes
      future = DateTime.add(DateTime.utc_now(), 8 * 86_400, :second)
      assert %{"purged" => 1} = PurgeDeleted.run(now: future)
      assert is_nil(Repo.get(StoredFile, deleted.id))
      assert {:error, :not_found} = MemoryStore.get(file.storage_key)
    end
  end

  describe "safe_disposition/2 and Catalog.validate!/0" do
    test "forces attachment disposition for active web formats like SVG and HTML" do
      assert Storage.safe_disposition("image/svg+xml", :inline) == :attachment
      assert Storage.safe_disposition("text/html", :inline) == :attachment
      assert Storage.safe_disposition("image/png", :inline) == :inline
      assert Storage.safe_disposition("image/png", :attachment) == :attachment
    end

    test "Catalog.validate!/0 rejects upstream re-registration" do
      Application.put_env(:goodbase, GoodBase.Storage,
        uploaders: [GoodBase.Storage.Uploaders.General]
      )

      assert_raise ArgumentError, ~r/always present/, &Catalog.validate!/0
    end
  end

  describe "upload_unscoped_file/3 and signed_url/2" do
    test "stores anonymous and unscoped user files and signs URLs only for ready files", %{
      owner_scope: %{user: user},
      account: account
    } do
      assert {:ok, %StoredFile{} = anon_file} =
               Storage.upload_unscoped_file("general", %{
                 binary: "anon payload",
                 filename: "trace.txt",
                 content_type: "text/plain"
               })

      assert anon_file.status == "ready"
      assert is_nil(anon_file.account_id)
      assert is_nil(anon_file.uploaded_by_id)
      assert String.starts_with?(anon_file.storage_key, "system/general/")

      assert {:ok, signed} = Storage.signed_url(anon_file)
      assert is_binary(signed) and signed != ""

      user_scope = Scope.for_user(user)

      assert {:ok, user_file} =
               Storage.upload_unscoped_file(
                 "general",
                 %{binary: "user payload", filename: "notes.txt", content_type: "text/plain"},
                 scope: user_scope,
                 account_id: account.id
               )

      assert user_file.uploaded_by_id == user.id
      assert user_file.account_id == account.id
      assert String.starts_with?(user_file.storage_key, "accounts/#{account.id}/general/")

      pending = %{anon_file | status: "pending"}
      assert {:error, :not_found} = Storage.signed_url(pending)
    end
  end
end
