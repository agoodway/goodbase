defmodule GoodBaseWeb.StorageControllerTest do
  use GoodBaseWeb.ConnCase, async: false

  import GoodBase.AccountsFixtures
  import GoodBase.AuthorizationFixtures

  alias GoodBase.Storage
  alias GoodBase.Storage.MemoryStore
  alias GoodBaseWeb.StorageLinks

  setup do
    MemoryStore.reset()
    on_exit(&MemoryStore.reset/0)
    account = account_fixture()
    user = user_fixture()
    _ = account_user_fixture(user, account, :owner)
    %{scope: account_scope_fixture(user, account)}
  end

  test "serves a ready file with a valid signed token and safe headers", %{
    conn: conn,
    scope: scope
  } do
    {:ok, file} =
      Storage.upload_file(scope, "general", %{
        binary: <<137, 80, 78, 71, 13, 10, 26, 10>>,
        filename: "logo.png",
        content_type: "image/png"
      })

    {:ok, path} = Storage.url(scope, file)
    assert String.starts_with?(path, "/storage/files/")

    conn = get(conn, path)
    assert response(conn, 200) == <<137, 80, 78, 71, 13, 10, 26, 10>>
    assert get_resp_header(conn, "x-content-type-options") == ["nosniff"]
    assert get_resp_header(conn, "content-disposition") == [~s(inline; filename="logo.png")]
  end

  test "returns 404 for tampered tokens and soft-deleted files", %{conn: conn, scope: scope} do
    assert get(conn, "/storage/files/not-a-valid-token").status == 404

    {:ok, file} =
      Storage.upload_file(scope, "general", %{
        binary: "secret",
        filename: "secret.txt",
        content_type: "text/plain"
      })

    token_path = StorageLinks.local_url(file)
    {:ok, _deleted} = Storage.delete_file(scope, file)

    assert get(conn, token_path).status == 404
  end

  test "forces attachment and octet-stream for non-inline types even when inline is requested", %{
    conn: conn,
    scope: scope
  } do
    {:ok, file} =
      Storage.upload_file(scope, "general", %{
        binary: "PK\x03\x04zipdata",
        filename: "archive.zip",
        content_type: "application/zip"
      })

    token_path = StorageLinks.local_url(file, disposition: :inline)
    conn = get(conn, token_path)

    assert conn.status == 200
    assert get_resp_header(conn, "content-type") == ["application/octet-stream"]
    assert get_resp_header(conn, "x-content-type-options") == ["nosniff"]
    assert [disposition] = get_resp_header(conn, "content-disposition")
    assert String.starts_with?(disposition, "attachment;")
  end
end
