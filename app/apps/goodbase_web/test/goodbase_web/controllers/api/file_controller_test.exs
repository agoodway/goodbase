defmodule GoodBaseWeb.Api.V1.FileControllerTest do
  use GoodBaseWeb.ConnCase, async: false
  use Mimic

  import GoodBase.AccountsFixtures
  import GoodBase.AuthorizationFixtures

  alias GoodBase.{Accounts, Settings, Storage}
  alias GoodBase.Settings.Cache, as: SettingsCache
  alias GoodBase.Storage.MemoryStore
  alias OpenApiSpex.TestAssertions

  setup do
    MemoryStore.reset()

    on_exit(fn ->
      MemoryStore.reset()

      for key <-
            ~w(storage:enabled storage:provider storage:bucket storage:region storage:direct_uploads) do
        SettingsCache.delete(key)
      end
    end)

    account = account_fixture(%{name: "Acme Files"})
    other_account = account_fixture(%{name: "Other Corp"})

    admin_user = user_fixture()
    admin_au = account_user_fixture(admin_user, account, :admin)

    member_user = user_fixture()
    member_au = account_user_fixture(member_user, account, :member)

    other_member = user_fixture()
    other_member_au = account_user_fixture(other_member, account, :member)

    other_acct_user = user_fixture()
    other_acct_au = account_user_fixture(other_acct_user, other_account, :admin)

    %{
      account: account,
      other_account: other_account,
      admin_user: admin_user,
      admin_au: admin_au,
      member_user: member_user,
      member_au: member_au,
      other_member_au: other_member_au,
      other_acct_au: other_acct_au,
      member_scope: account_scope_fixture(member_user, account),
      admin_scope: account_scope_fixture(admin_user, account),
      other_acct_scope: account_scope_fixture(other_acct_user, other_account)
    }
  end

  # `{token, account slug}` of a signed-in member.
  defp api_token(account_user, scopes \\ ["api:read", "api:write"]) do
    {account_user.user_id |> Accounts.get_user() |> oauth_access_token_fixture(scopes: scopes),
     Accounts.get_account(account_user.account_id).slug}
  end

  defp api_conn(conn, {token, slug}) do
    conn |> api_conn(token) |> put_req_header("x-goodbase-account", slug)
  end

  defp api_conn(conn, token) do
    conn
    |> put_req_header("accept", "application/json")
    |> put_req_header("authorization", "Bearer " <> token)
  end

  describe "POST /api/v1/files" do
    test "uploads via JSON base64 and matches StoredFileResponse schema", %{
      conn: conn,
      member_au: member_au
    } do
      payload = "hello from api"

      body =
        conn
        |> api_conn(api_token(member_au))
        |> post("/api/v1/files", %{
          "filename" => "notes.txt",
          "content_type" => "text/plain",
          "content_base64" => Base.encode64(payload),
          "metadata" => %{"source" => "cli"}
        })
        |> json_response(201)

      TestAssertions.assert_schema(body, "StoredFileResponse", GoodBaseWeb.ApiSpec.spec())

      data = body["data"]
      assert data["filename"] == "notes.txt"
      assert data["content_type"] == "text/plain"
      assert data["byte_size"] == byte_size(payload)
      assert data["uploader"] == "general"
      assert data["status"] == "ready"
      assert data["metadata"] == %{"source" => "cli"}
      refute Map.has_key?(data, "storage_key")
      refute Map.has_key?(data, "bucket")
    end

    test "uploads via multipart/form-data", %{conn: conn, member_au: member_au} do
      tmp = Path.join(System.tmp_dir!(), "api-upload-#{System.unique_integer([:positive])}.png")
      png = <<137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 0>>
      File.write!(tmp, png)
      on_exit(fn -> File.rm(tmp) end)

      upload = %Plug.Upload{path: tmp, filename: "badge.png", content_type: "image/png"}

      body =
        conn
        |> api_conn(api_token(member_au))
        |> post("/api/v1/files", %{
          "file" => upload,
          "uploader" => "general",
          "metadata" => Jason.encode!(%{"kind" => "badge"})
        })
        |> json_response(201)

      TestAssertions.assert_schema(body, "StoredFileResponse", GoodBaseWeb.ApiSpec.spec())
      assert body["data"]["filename"] == "badge.png"
      assert body["data"]["byte_size"] == byte_size(png)
      assert body["data"]["metadata"] == %{"kind" => "badge"}
    end

    test "rejects disallowed extensions, bad base64, missing scope, and disabled storage", %{
      conn: conn,
      member_au: member_au,
      admin_scope: admin_scope
    } do
      rw = api_token(member_au)
      ro = api_token(member_au, ["api:read"])

      assert conn
             |> api_conn(ro)
             |> post("/api/v1/files", %{
               "filename" => "a.txt",
               "content_base64" => Base.encode64("hi")
             })
             |> json_response(403)

      assert %{"errors" => %{"file" => [_]}} =
               conn
               |> api_conn(rw)
               |> post("/api/v1/files", %{
                 "filename" => "evil.exe",
                 "content_base64" => Base.encode64("MZ")
               })
               |> json_response(422)

      assert %{"errors" => %{"content_base64" => ["is invalid"]}} =
               conn
               |> api_conn(rw)
               |> post("/api/v1/files", %{
                 "filename" => "bad.txt",
                 "content_base64" => "%%%not-base64%%%"
               })
               |> json_response(422)

      :ok = Settings.put("storage:enabled", false, admin_scope)

      assert %{"errors" => %{"detail" => "File uploads are currently disabled"}} =
               conn
               |> api_conn(rw)
               |> post("/api/v1/files", %{
                 "filename" => "a.txt",
                 "content_base64" => Base.encode64("hi")
               })
               |> json_response(503)
    end
  end

  describe "GET /api/v1/files, GET /api/v1/files/:id, and GET /api/v1/files/:id/url" do
    test "lists only the account's ready files with filtering and cursor pagination", %{
      conn: conn,
      member_au: member_au,
      member_scope: member_scope,
      other_acct_scope: other_acct_scope
    } do
      {:ok, f1} =
        Storage.upload_file(member_scope, "general", %{
          binary: "first",
          filename: "alpha-report.txt",
          content_type: "text/plain"
        })

      {:ok, f2} =
        Storage.upload_file(member_scope, "general", %{
          binary: "second",
          filename: "beta-report.txt",
          content_type: "text/plain"
        })

      {:ok, other_file} =
        Storage.upload_file(other_acct_scope, "general", %{
          binary: "secret",
          filename: "other-account.txt",
          content_type: "text/plain"
        })

      token = api_token(member_au, ["api:read"])

      page1 =
        conn
        |> api_conn(token)
        |> get("/api/v1/files?limit=1")
        |> json_response(200)

      TestAssertions.assert_schema(page1, "StoredFileListResponse", GoodBaseWeb.ApiSpec.spec())
      assert length(page1["data"]) == 1
      assert is_binary(page1["next_after"])

      page2 =
        conn
        |> api_conn(token)
        |> get("/api/v1/files?limit=1&after=#{page1["next_after"]}")
        |> json_response(200)

      assert length(page2["data"]) == 1
      seen_ids = Enum.map(page1["data"] ++ page2["data"], & &1["id"]) |> MapSet.new()
      assert seen_ids == MapSet.new([f1.id, f2.id])
      refute MapSet.member?(seen_ids, other_file.id)

      filtered =
        conn
        |> api_conn(token)
        |> get("/api/v1/files?filename=alpha")
        |> json_response(200)

      assert Enum.map(filtered["data"], & &1["id"]) == [f1.id]

      # Cross-account file returns 404
      assert conn
             |> api_conn(token)
             |> get("/api/v1/files/#{other_file.id}")
             |> json_response(404)

      # Invalid limit returns 422
      assert conn |> api_conn(token) |> get("/api/v1/files?limit=999") |> json_response(422)
    end

    test "fetches file details and mints a working absolute download URL", %{
      conn: conn,
      member_au: member_au,
      member_scope: member_scope
    } do
      payload = "downloadable contents"

      {:ok, file} =
        Storage.upload_file(member_scope, "general", %{
          binary: payload,
          filename: "readme.txt",
          content_type: "text/plain"
        })

      token = api_token(member_au, ["api:read"])

      show_body =
        conn
        |> api_conn(token)
        |> get("/api/v1/files/#{file.id}")
        |> json_response(200)

      TestAssertions.assert_schema(show_body, "StoredFileResponse", GoodBaseWeb.ApiSpec.spec())
      assert show_body["data"]["id"] == file.id

      url_body =
        conn
        |> api_conn(token)
        |> get("/api/v1/files/#{file.id}/url?disposition=attachment")
        |> json_response(200)

      TestAssertions.assert_schema(url_body, "FileUrlResponse", GoodBaseWeb.ApiSpec.spec())
      assert url_body["data"]["disposition"] == "attachment"
      assert is_integer(url_body["data"]["expires_in"])
      assert %URI{path: download_path} = URI.parse(url_body["data"]["url"])
      assert String.starts_with?(download_path, "/storage/files/")

      download_conn = get(build_conn(), download_path)
      assert response(download_conn, 200) == payload
    end
  end

  describe "POST /api/v1/files/presign and POST /api/v1/files/:id/confirm" do
    test "returns 422 on memory backend where direct uploads are unsupported", %{
      conn: conn,
      member_au: member_au
    } do
      body =
        conn
        |> api_conn(api_token(member_au))
        |> post("/api/v1/files/presign", %{
          "filename" => "photo.png",
          "content_type" => "image/png",
          "byte_size" => 1024
        })
        |> json_response(422)

      assert %{"errors" => %{"storage" => [_]}} = body
    end

    test "presigns an R2 PUT upload and confirms it via HeadObject", %{
      conn: conn,
      member_au: member_au,
      admin_scope: admin_scope
    } do
      original_env = Application.get_env(:goodbase, GoodBase.Storage, [])

      on_exit(fn ->
        Application.put_env(:goodbase, GoodBase.Storage, original_env)
      end)

      Application.put_env(
        :goodbase,
        GoodBase.Storage,
        Keyword.merge(original_env,
          use_memory_backend: false,
          access_key_id: "ak_api_test",
          secret_access_key: "sk_api_test",
          r2_account_id: "acct42"
        )
      )

      :ok = Settings.put("storage:provider", "r2", admin_scope)
      :ok = Settings.put("storage:bucket", "api-bucket", admin_scope)
      :ok = Settings.put("storage:region", "auto", admin_scope)
      :ok = Settings.put("storage:direct_uploads", true, admin_scope)

      token = api_token(member_au)

      presign_body =
        conn
        |> api_conn(token)
        |> post("/api/v1/files/presign", %{
          "filename" => "chart.png",
          "content_type" => "image/png",
          "byte_size" => 2048
        })
        |> json_response(201)

      TestAssertions.assert_schema(
        presign_body,
        "FilePresignResponse",
        GoodBaseWeb.ApiSpec.spec()
      )

      file_id = presign_body["data"]["file"]["id"]
      assert presign_body["data"]["file"]["status"] == "pending"
      assert presign_body["data"]["upload"]["method"] == "PUT"

      assert presign_body["data"]["upload"]["url"] =~
               "acct42.r2.cloudflarestorage.com/api-bucket/"

      expect(ExAws, :request, fn %ExAws.Operation.S3{http_method: :head}, _overrides ->
        {:ok,
         %{
           status_code: 200,
           headers: [
             {"Content-Length", "2048"},
             {"Content-Type", "image/png"},
             {"ETag", "\"etag-api-1\""}
           ]
         }}
      end)

      confirm_body =
        build_conn()
        |> api_conn(token)
        |> post("/api/v1/files/#{file_id}/confirm", %{"metadata" => %{"verified" => true}})
        |> json_response(200)

      TestAssertions.assert_schema(confirm_body, "StoredFileResponse", GoodBaseWeb.ApiSpec.spec())
      assert confirm_body["data"]["status"] == "ready"
      assert confirm_body["data"]["etag"] == "etag-api-1"
      assert confirm_body["data"]["metadata"] == %{"verified" => true}
    end
  end

  describe "DELETE /api/v1/files/:id" do
    test "allows uploader or admin with files:manage, forbids other members", %{
      conn: conn,
      admin_au: admin_au,
      member_au: member_au,
      other_member_au: other_member_au,
      member_scope: member_scope
    } do
      {:ok, file1} =
        Storage.upload_file(member_scope, "general", %{
          binary: "one",
          filename: "mine.txt",
          content_type: "text/plain"
        })

      {:ok, file2} =
        Storage.upload_file(member_scope, "general", %{
          binary: "two",
          filename: "admin-deletable.txt",
          content_type: "text/plain"
        })

      # Another member cannot delete someone else's upload
      assert conn
             |> api_conn(api_token(other_member_au))
             |> delete("/api/v1/files/#{file1.id}")
             |> json_response(403)

      # Uploader can delete their own file
      assert build_conn()
             |> api_conn(api_token(member_au))
             |> delete("/api/v1/files/#{file1.id}")
             |> response(204) == ""

      # Admin (with files:manage) can delete another member's file
      assert build_conn()
             |> api_conn(api_token(admin_au))
             |> delete("/api/v1/files/#{file2.id}")
             |> response(204) == ""

      # Already deleted returns 404
      assert build_conn()
             |> api_conn(api_token(member_au))
             |> get("/api/v1/files/#{file1.id}")
             |> json_response(404)
    end
  end

  describe "a service account" do
    test "uploads, is named as the uploader, and deletes only its own file", %{
      conn: conn,
      account: account,
      member_scope: member_scope
    } do
      service =
        service_account_fixture(account,
          permissions: ["files:view", "files:upload", "files:delete"]
        )

      token = service_account_api_key_fixture(service)

      body =
        conn
        |> api_conn(token)
        |> post("/api/v1/files", %{
          "filename" => "nightly.txt",
          "content_base64" => Base.encode64("export")
        })
        |> json_response(201)

      TestAssertions.assert_schema(body, "StoredFileResponse", GoodBaseWeb.ApiSpec.spec())
      assert body["data"]["uploaded_by_service_account_id"] == service.id
      assert body["data"]["uploaded_by_id"] == nil

      {:ok, theirs} =
        Storage.upload_file(member_scope, "general", %{
          binary: "mine",
          filename: "mine.txt",
          content_type: "text/plain"
        })

      shown = conn |> api_conn(token) |> get("/api/v1/files/#{theirs.id}") |> json_response(200)
      assert shown["data"]["uploaded_by_service_account_id"] == nil
      assert shown["data"]["uploaded_by_id"] == member_scope.user.id

      assert conn |> api_conn(token) |> delete("/api/v1/files/#{theirs.id}") |> json_response(403)

      assert conn
             |> api_conn(token)
             |> delete("/api/v1/files/#{body["data"]["id"]}")
             |> response(204)
    end

    test "needs each file permission and never sees another account's file", %{
      conn: conn,
      account: account,
      other_acct_scope: other_scope
    } do
      viewer = service_account_api_key_fixture(account, permissions: ["files:view"])

      {:ok, other} =
        Storage.upload_file(other_scope, "general", %{
          binary: "secret",
          filename: "secret.txt",
          content_type: "text/plain"
        })

      assert conn |> api_conn(viewer) |> get("/api/v1/files") |> json_response(200) == %{
               "data" => [],
               "next_after" => nil
             }

      assert conn |> api_conn(viewer) |> get("/api/v1/files/#{other.id}") |> json_response(404)

      assert conn
             |> api_conn(viewer)
             |> post("/api/v1/files", %{"filename" => "a.txt", "content_base64" => "aGk="})
             |> json_response(403)
    end
  end
end
