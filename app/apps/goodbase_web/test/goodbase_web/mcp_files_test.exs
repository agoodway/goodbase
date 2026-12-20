defmodule GoodBaseWeb.MCPFilesTest do
  use GoodBaseWeb.MCPCase, async: false
  use Mimic

  import Ecto.Query

  alias GoodBase.{Repo, Settings, Storage}
  alias GoodBase.Settings.Cache, as: SettingsCache
  alias GoodBase.Storage.{MemoryStore, StoredFile}

  setup_all do
    GoodBase.MCPEnv.put_mcp_server(GoodBase.Storage.MCP.Server)
  end

  setup :set_mimic_global
  setup :setup_mcp_account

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
        storage:upload_url_ttl_seconds
      ) do
        SettingsCache.delete(key)
      end
    end)

    :ok
  end

  defp tool(mcp, name, arguments \\ %{}) do
    conn = post_mcp(build_conn(), mcp.account, mcp.token, call(name, 1, arguments))

    case json_response(conn, 200) do
      %{"result" => %{"isError" => true, "content" => [%{"text" => text} | _]}} -> {:error, text}
      %{"result" => %{"structuredContent" => content}} -> {:ok, content}
    end
  end

  defp put_storage_setting(user, key, value) do
    :ok = Settings.put(key, value, user_scope_fixture(user))
  end

  defp member_with_permissions(account, permissions) do
    user = user_fixture()
    account_user = account_user_fixture(user, account, nil)
    role = role_fixture(account, permissions: permissions)
    :ok = assign_role(account_user, role)
    user
  end

  test "tools/list advertises the eight storage tools and whoami with hints", %{mcp: mcp} do
    GoodBase.MCPEnv.put_extra_mcp_components([])
    conn = post_mcp(build_conn(), mcp.account, mcp.token, request(1, "tools/list"))
    tools = Map.new(json_response(conn, 200)["result"]["tools"], &{&1["name"], &1})

    assert tools |> Map.keys() |> Enum.sort() ==
             ~w(confirm_file_upload delete_file get_file get_file_url
                list_file_uploaders list_files presign_file_upload upload_file whoami)

    for name <- ~w(list_file_uploaders list_files get_file get_file_url whoami) do
      assert tools[name]["annotations"]["readOnlyHint"] == true, name
    end

    assert tools["delete_file"]["annotations"]["destructiveHint"] == true
  end

  test "list_file_uploaders reports capabilities without leaking credentials or buckets", %{
    mcp: mcp
  } do
    assert {:ok, %{"storage_enabled" => true, "uploaders" => uploaders}} =
             tool(mcp, "list_file_uploaders")

    assert Enum.any?(uploaders, fn u ->
             u["key"] == "general" and u["visibility"] == "private" and
               is_integer(u["max_file_size"]) and u["direct_upload"] == false
           end)
  end

  test "upload, inspect, paginate, mint working download URL, and soft-delete a file", %{
    mcp: mcp
  } do
    {:ok, first} =
      tool(mcp, "upload_file", %{
        "filename" => "alpha-report.txt",
        "content_base64" => Base.encode64("alpha body"),
        "content_type" => "text/plain",
        "metadata" => %{"source" => "mcp"}
      })

    assert first["filename"] == "alpha-report.txt"
    assert first["content_type"] == "text/plain"
    assert first["byte_size"] == 10
    assert first["status"] == "ready"
    assert first["metadata"] == %{"source" => "mcp"}
    refute Map.has_key?(first, "storage_key")
    refute Map.has_key?(first, "bucket")

    # Backdate `first` so newest-first ordering is deterministic across same-second inserts
    earlier = DateTime.add(DateTime.utc_now() |> DateTime.truncate(:second), -5, :second)

    Repo.update_all(from(f in StoredFile, where: f.id == ^first["id"]),
      set: [inserted_at: earlier]
    )

    {:ok, second} =
      tool(mcp, "upload_file", %{
        "filename" => "beta-notes.txt",
        "content_base64" => Base.encode64("beta body")
      })

    assert {:ok, got} = tool(mcp, "get_file", %{"id" => first["id"]})
    assert got["id"] == first["id"]
    refute Map.has_key?(got, "storage_key")
    refute Map.has_key?(got, "bucket")

    # Pagination and filtering
    assert {:ok, %{"files" => [page1_item], "next_after" => cursor}} =
             tool(mcp, "list_files", %{"limit" => 1})

    assert page1_item["id"] == second["id"]
    assert cursor == second["id"]

    assert {:ok, %{"files" => [page2_item], "next_after" => page2_cursor}} =
             tool(mcp, "list_files", %{"limit" => 1, "after" => cursor})

    assert page2_item["id"] == first["id"]
    assert page2_cursor == first["id"]

    assert {:ok, %{"files" => [], "next_after" => nil}} =
             tool(mcp, "list_files", %{"limit" => 1, "after" => page2_cursor})

    assert {:ok, %{"files" => [filtered]}} =
             tool(mcp, "list_files", %{"filename" => "alpha", "uploader" => "general"})

    assert filtered["id"] == first["id"]

    # Mint signed absolute download URL and fetch the bytes through StorageController
    assert {:ok, %{"url" => url, "disposition" => "attachment", "expires_in" => ttl}} =
             tool(mcp, "get_file_url", %{"id" => first["id"], "disposition" => "attachment"})

    assert String.starts_with?(url, GoodBaseWeb.Endpoint.url() <> "/storage/files/")
    assert is_integer(ttl) and ttl > 0

    path = URI.parse(url).path
    dl_conn = get(build_conn(), path)
    assert dl_conn.status == 200
    assert dl_conn.resp_body == "alpha body"

    # Soft delete
    assert {:ok, %{"deleted" => deleted_id}} = tool(mcp, "delete_file", %{"id" => first["id"]})
    assert deleted_id == first["id"]
    assert {:error, "Not found in this account."} = tool(mcp, "get_file", %{"id" => first["id"]})

    reloaded = Repo.get!(StoredFile, first["id"])
    assert reloaded.status == "deleted"
  end

  test "a service account's upload names it as the uploader, and it can delete the file", %{
    account: account,
    mcp: mcp
  } do
    service =
      service_account_fixture(account, permissions: ~w(files:view files:upload files:delete))

    service_mcp = %{
      account: account,
      token: service_account_api_key_fixture(service, scopes: ["mcp:read", "mcp:write"])
    }

    upload = %{"filename" => "bot.txt", "content_base64" => Base.encode64("bot")}

    assert {:ok, file} = tool(service_mcp, "upload_file", upload)
    assert file["uploaded_by_service_account_id"] == service.id
    assert file["uploaded_by_id"] == nil

    assert {:ok, mine} = tool(mcp, "upload_file", upload)
    assert mine["uploaded_by_service_account_id"] == nil

    assert {:error, _} = tool(service_mcp, "delete_file", %{"id" => mine["id"]})
    assert {:ok, %{"deleted" => _}} = tool(service_mcp, "delete_file", %{"id" => file["id"]})
  end

  test "non-inline content types always force attachment disposition in get_file_url", %{
    mcp: mcp
  } do
    {:ok, archive} =
      tool(mcp, "upload_file", %{
        "filename" => "bundle.zip",
        "content_base64" => Base.encode64("PK\x03\x04"),
        "content_type" => "application/zip"
      })

    assert {:ok, %{"disposition" => "attachment"}} =
             tool(mcp, "get_file_url", %{"id" => archive["id"], "disposition" => "inline"})
  end

  test "direct presign and confirm flow on S3/R2 provider via ExAws", %{
    user: user,
    mcp: mcp
  } do
    current = Application.get_env(:goodbase, GoodBase.Storage, [])

    Application.put_env(
      :goodbase,
      GoodBase.Storage,
      Keyword.merge(current,
        use_memory_backend: false,
        access_key_id: "AKIA_TEST",
        secret_access_key: "SECRET_TEST"
      )
    )

    put_storage_setting(user, "storage:provider", "r2")
    put_storage_setting(user, "storage:bucket", "mcp-bucket")
    put_storage_setting(user, "storage:endpoint", "https://acct.r2.cloudflarestorage.com")
    put_storage_setting(user, "storage:direct_uploads", true)

    assert {:ok, %{"file" => pending, "upload" => upload}} =
             tool(mcp, "presign_file_upload", %{
               "filename" => "invoice.pdf",
               "content_type" => "application/pdf",
               "byte_size" => 2048,
               "metadata" => %{"invoice_number" => "INV-42"}
             })

    assert pending["status"] == "pending"
    assert pending["storage_provider"] == "r2"
    refute Map.has_key?(pending, "storage_key")
    refute Map.has_key?(pending, "bucket")
    assert upload["method"] == "PUT"
    assert upload["url"] =~ "acct.r2.cloudflarestorage.com"
    assert upload["headers"]["content-type"] == "application/pdf"

    expect(ExAws, :request, fn %ExAws.Operation.S3{http_method: :head}, _overrides ->
      {:ok, %{status_code: 200, headers: [{"content-length", "2048"}, {"etag", "\"etag-mcp\""}]}}
    end)

    assert {:ok, confirmed} =
             tool(mcp, "confirm_file_upload", %{
               "id" => pending["id"],
               "metadata" => %{"verified" => true}
             })

    assert confirmed["id"] == pending["id"]
    assert confirmed["status"] == "ready"
    assert confirmed["etag"] == "etag-mcp"
    assert confirmed["metadata"] == %{"invoice_number" => "INV-42", "verified" => true}
    refute Map.has_key?(confirmed, "storage_key")
    refute Map.has_key?(confirmed, "bucket")

    assert {:ok, %{"url" => signed_get, "disposition" => "inline"}} =
             tool(mcp, "get_file_url", %{"id" => confirmed["id"], "disposition" => "inline"})

    assert signed_get =~ "X-Amz-Signature="
  end

  test "validation errors, disabled storage, and unsupported direct uploads return clear tool errors",
       %{user: user, mcp: mcp} do
    assert {:error, "content_base64 must be valid base64."} =
             tool(mcp, "upload_file", %{
               "filename" => "bad.txt",
               "content_base64" => "%%%not-base64%%%"
             })

    assert {:error, "File type is not accepted by this uploader."} =
             tool(mcp, "upload_file", %{
               "filename" => "diagram.svg",
               "content_base64" => Base.encode64("<svg></svg>"),
               "content_type" => "image/svg+xml"
             })

    assert {:error, "Unknown uploader. Call list_file_uploaders."} =
             tool(mcp, "upload_file", %{
               "filename" => "a.txt",
               "content_base64" => Base.encode64("hi"),
               "uploader" => "no_such_uploader"
             })

    assert {:error, "Direct presigned uploads are not enabled" <> _} =
             tool(mcp, "presign_file_upload", %{
               "filename" => "a.txt",
               "content_type" => "text/plain",
               "byte_size" => 4
             })

    put_storage_setting(user, "storage:enabled", false)

    assert {:error, "File uploads are currently disabled."} =
             tool(mcp, "upload_file", %{
               "filename" => "blocked.txt",
               "content_base64" => Base.encode64("hi")
             })
  end

  test "cross-account isolation prevents reading, confirming, or deleting another account's files",
       %{mcp: mcp} do
    other_account = account_fixture()
    other_owner = user_fixture()
    _ = account_user_fixture(other_owner, other_account, :owner)
    other_scope = account_scope_fixture(other_owner, other_account)

    {:ok, other_file} =
      Storage.upload_file(other_scope, "general", %{
        filename: "secret.txt",
        binary: "top secret",
        content_type: "text/plain"
      })

    for {name, args} <- [
          {"get_file", %{"id" => other_file.id}},
          {"get_file_url", %{"id" => other_file.id}},
          {"confirm_file_upload", %{"id" => other_file.id}},
          {"delete_file", %{"id" => other_file.id}},
          {"get_file", %{"id" => "not-a-uuid"}}
        ] do
      assert tool(mcp, name, args) == {:error, "Not found in this account."}, name
    end

    assert {:ok, %{"files" => []}} = tool(mcp, "list_files")
    assert Repo.get!(StoredFile, other_file.id).status == "ready"
  end

  test "enforces OAuth scopes and RBAC permissions including owner vs files:manage deletes", %{
    user: owner,
    account: account,
    mcp: owner_mcp
  } do
    {:ok, owner_file} =
      tool(owner_mcp, "upload_file", %{
        "filename" => "owner-doc.txt",
        "content_base64" => Base.encode64("owner data")
      })

    # Read-only OAuth token cannot call write tools
    read_only_token = access_token(owner, account, scope: "mcp:read")

    conn =
      post_mcp(
        build_conn(),
        account,
        read_only_token,
        call("upload_file", 1, %{
          "filename" => "x.txt",
          "content_base64" => Base.encode64("x")
        })
      )

    assert json_response(conn, 403)["error"] == "insufficient_scope"

    # Write-only OAuth token cannot call read tools
    write_only_token = access_token(owner, account, scope: "mcp:write")
    conn = post_mcp(build_conn(), account, write_only_token, call("list_files", 2))
    assert json_response(conn, 403)["error"] == "insufficient_scope"

    # Member with only files:view cannot upload or delete
    viewer = member_with_permissions(account, ["mcp:connect", "files:view"])
    viewer_mcp = %{account: account, token: access_token(viewer, account)}

    assert {:ok, %{"files" => [_]}} = tool(viewer_mcp, "list_files")
    assert {:ok, %{"id" => _}} = tool(viewer_mcp, "get_file", %{"id" => owner_file["id"]})

    conn =
      post_mcp(
        build_conn(),
        account,
        viewer_mcp.token,
        call("upload_file", 3, %{
          "filename" => "nope.txt",
          "content_base64" => Base.encode64("nope")
        })
      )

    assert %{
             "error" => %{"code" => -32_003, "message" => "Missing permission: files:upload"}
           } = json_response(conn, 200)

    conn =
      post_mcp(
        build_conn(),
        account,
        viewer_mcp.token,
        call("delete_file", 4, %{"id" => owner_file["id"]})
      )

    assert %{
             "error" => %{"code" => -32_003, "message" => "Missing permission: files:delete"}
           } = json_response(conn, 200)

    # Member with files:view + files:upload + files:delete (no files:manage) can delete own file,
    # not owner's file
    contributor =
      member_with_permissions(account, [
        "mcp:connect",
        "files:view",
        "files:upload",
        "files:delete"
      ])

    contributor_mcp = %{account: account, token: access_token(contributor, account)}

    assert {:ok, own_file} =
             tool(contributor_mcp, "upload_file", %{
               "filename" => "mine.txt",
               "content_base64" => Base.encode64("my file")
             })

    assert {:error, "Not allowed for this member."} =
             tool(contributor_mcp, "delete_file", %{"id" => owner_file["id"]})

    assert {:ok, %{"deleted" => deleted_id}} =
             tool(contributor_mcp, "delete_file", %{"id" => own_file["id"]})

    assert deleted_id == own_file["id"]

    # Member with files:manage + files:delete can delete another member's file
    manager =
      member_with_permissions(account, [
        "mcp:connect",
        "files:view",
        "files:delete",
        "files:manage"
      ])

    manager_mcp = %{account: account, token: access_token(manager, account)}

    assert {:ok, %{"deleted" => owner_deleted_id}} =
             tool(manager_mcp, "delete_file", %{"id" => owner_file["id"]})

    assert owner_deleted_id == owner_file["id"]
  end
end
