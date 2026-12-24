defmodule GoodBaseWeb.Admin.FilesLiveTest do
  use GoodBaseWeb.ConnCase, async: false

  import GoodBase.AccountsFixtures
  import Phoenix.LiveViewTest

  alias GoodBase.{Settings, Storage}
  alias GoodBase.Settings.Cache, as: SettingsCache
  alias GoodBase.Storage.MemoryStore

  setup do
    MemoryStore.reset()

    on_exit(fn ->
      MemoryStore.reset()
      SettingsCache.delete("storage:enabled")
    end)

    :ok
  end

  describe "access" do
    test "signed-out users go to login", %{conn: conn} do
      assert {:error, {:redirect, %{to: "/users/log-in"}}} = live(conn, ~p"/admin/files")
    end

    test "non-superadmins get a 404", %{conn: conn} do
      %{conn: conn} = register_and_log_in_user(%{conn: conn})
      assert_error_sent 404, fn -> get(conn, ~p"/admin/files") end
    end
  end

  describe "page" do
    setup :register_and_log_in_superadmin

    test "uploads, filters, inspects, downloads, soft-deletes, and purges a file", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, ~p"/admin/files")

      assert has_element?(view, "#admin-files-stats")
      assert has_element?(view, "#admin-files-empty")

      # Open upload modal and upload a file via Forms.upload/1 + Storage.Upload
      view |> element("#admin-files-upload-btn") |> render_click()
      assert has_element?(view, "#admin-upload-dialog")

      input =
        file_input(view, "#admin-upload-form", :admin_file, [
          %{
            name: "quarterly-notes.txt",
            content: "Q4 numbers look strong",
            type: "text/plain"
          }
        ])

      assert render_upload(input, "quarterly-notes.txt") =~ "100%"
      view |> form("#admin-upload-form") |> render_submit()

      refute has_element?(view, "#admin-upload-dialog")
      refute has_element?(view, "#admin-files-empty")

      [file] = Storage.list_all_files()
      assert file.filename == "quarterly-notes.txt"
      assert has_element?(view, "#admin-file-#{file.id}", "quarterly-notes.txt")

      # Filter by filename via URL
      {:ok, filtered_view, _html} = live(conn, ~p"/admin/files?filename=ilike.*nomatch*")
      assert has_element?(filtered_view, "#admin-files-empty")

      # Inspect in slide-over sheet and verify signed download link
      view |> element("#inspect-file-#{file.id}") |> render_click()
      assert has_element?(view, "#admin-file-sheet", file.storage_key)
      assert has_element?(view, "#admin-file-download")
      view |> element("#admin-file-sheet .modal-close-btn") |> render_click()
      refute has_element?(view, "#admin-file-sheet")

      # Soft-delete via confirm dialog
      view |> element("#delete-file-#{file.id}") |> render_click()
      assert has_element?(view, "#confirm-delete-file")
      view |> element("#confirm-delete-file-confirm") |> render_click()
      assert {:ok, %{status: "deleted"}} = Storage.get_file_admin(file.id)

      # Permanently purge via confirm dialog
      view |> element("#purge-file-#{file.id}") |> render_click()
      assert has_element?(view, "#confirm-purge-file")
      view |> element("#confirm-purge-file-confirm") |> render_click()
      assert {:error, :not_found} = Storage.get_file_admin(file.id)
      assert has_element?(view, "#admin-files-empty")
    end

    test "names the service account that uploaded a file", %{conn: conn} do
      service =
        service_account_fixture(account_fixture(),
          permissions: ["files:upload"],
          name: "Nightly export"
        )

      {:ok, %{scope: scope}} =
        service
        |> service_account_api_key_fixture()
        |> GoodBase.Credentials.authenticate_bearer(channel: :api)

      {:ok, file} =
        Storage.upload_file(scope, "general", %{
          binary: "rows",
          filename: "rows.txt",
          content_type: "text/plain"
        })

      {:ok, view, _html} = live(conn, ~p"/admin/files")
      view |> element("#inspect-file-#{file.id}") |> render_click()
      assert has_element?(view, "#admin-file-sheet", "Nightly export (service account)")
    end

    test "disables upload drop zone when storage:enabled is false", %{
      conn: conn,
      scope: scope
    } do
      :ok = Settings.put("storage:enabled", false, scope)
      {:ok, view, _html} = live(conn, ~p"/admin/files")

      view |> element("#admin-files-upload-btn") |> render_click()
      assert has_element?(view, ".ui-upload-drop-disabled")
      assert has_element?(view, "#admin-upload-submit[disabled]")
    end
  end
end
