defmodule GoodBaseWeb.Admin.EmailTemplatesLiveTest do
  use GoodBaseWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  alias GoodBase.EmailTemplates
  alias GoodBase.EmailTemplates.Override
  alias GoodBase.Repo

  defp flush_emails do
    receive do
      {:email, _} -> flush_emails()
    after
      0 -> :ok
    end
  end

  describe "access" do
    test "signed-out users go to login", %{conn: conn} do
      assert {:error, {:redirect, %{to: "/users/log-in"}}} =
               live(conn, ~p"/admin/email-templates")
    end

    test "non-superadmins get a 404", %{conn: conn} do
      %{conn: conn} = register_and_log_in_user(%{conn: conn})
      assert_error_sent 404, fn -> get(conn, ~p"/admin/email-templates/accounts:login_link") end
    end
  end

  describe "pages" do
    setup :register_and_log_in_superadmin

    test "lists every template and opens one", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/admin/email-templates")

      assert has_element?(view, "#email-template-accounts-login_link-status", "Default")
      assert has_element?(view, "#email-template-notifications-digest")

      {:ok, edit, _html} =
        view
        |> element("#email-template-link-accounts-login_link")
        |> render_click()
        |> follow_redirect(conn)

      assert has_element?(edit, "#email-template-preview-subject", "Log in instructions")
      # The editor starts from the default source of every part.
      assert has_element?(edit, ~s(#template_subject[value^="Log in instructions"]))
      assert has_element?(edit, "#template_text_body", "{{ url }}")
      assert has_element?(edit, "#template_html_body", "{{ url }}")
      assert has_element?(edit, "#email-template-preview-html")
    end

    test "previews an edit, refuses an unknown variable, then saves", %{conn: conn, user: user} do
      {:ok, view, _html} = live(conn, ~p"/admin/email-templates/accounts:login_link")

      view
      |> form("#email-template-form", template: %{subject: "Hello {{ user.email }}"})
      |> render_change()

      assert has_element?(view, "#email-template-preview-subject", "Hello ada@example.com")

      view
      |> form("#email-template-form", template: %{subject: "Hello {{ user.emial }}"})
      |> render_submit()

      assert has_element?(view, "#email-template-form", "Undefined variable user.emial")
      assert Repo.all(Override) == []

      view
      |> form("#email-template-form", template: %{subject: "Hello {{ user.email }}"})
      |> render_submit()

      assert %Override{subject: "Hello {{ user.email }}", text_body: nil, html_body: nil} =
               override = Repo.get_by!(Override, key: "accounts:login_link")

      assert override.updated_by_id == user.id
      assert has_element?(view, "#email-template-status", "Customized")
    end

    test "sends a test of the unsaved edit to the superadmin", %{conn: conn, user: user} do
      {:ok, view, _html} = live(conn, ~p"/admin/email-templates/accounts:login_link")

      view
      |> form("#email-template-form", template: %{subject: "Draft subject"})
      |> render_change()

      flush_emails()
      view |> element("#send-test-email-template") |> render_click()

      assert_received {:email, email}
      assert email.subject == "[Test] Draft subject"
      assert email.to == [{"", user.email}]
      assert email.text_body =~ "https://example.com/users/log-in/SAMPLE-TOKEN"
    end

    test "resets an override to the defaults", %{conn: conn, user: user} do
      {:ok, _} = EmailTemplates.save("accounts:login_link", %{"subject" => "Custom"}, user)
      {:ok, view, _html} = live(conn, ~p"/admin/email-templates/accounts:login_link")

      view |> element("#reset-email-template") |> render_click()
      view |> element("#reset-email-template-dialog-confirm") |> render_click()

      assert Repo.all(Override) == []
      assert has_element?(view, "#email-template-status", "Default")
      assert has_element?(view, "#email-template-preview-subject", "Log in instructions")
    end

    test "deletes an override whose template left the catalog", %{conn: conn} do
      Repo.insert!(%Override{key: "gone:old", subject: "x"})
      {:ok, view, _html} = live(conn, ~p"/admin/email-templates")

      view |> element("#delete-email-template-gone-old") |> render_click()
      view |> element("#delete-email-template-confirm") |> render_click()

      assert Repo.all(Override) == []
    end

    test "edits the layout: previews, refuses one without content, saves and resets",
         %{conn: conn, user: user} do
      {:ok, index, _html} = live(conn, ~p"/admin/email-templates")
      assert has_element?(index, "#email-layout-status", "Default")

      {:ok, view, _html} =
        index |> element("#email-layout-link") |> render_click() |> follow_redirect(conn)

      assert has_element?(view, "#layout_html_body", "{{ content }}")

      layout = "<main><h1>Acme</h1>{{ content }}</main>"
      view |> form("#email-layout-form", layout: %{html_body: layout}) |> render_change()
      assert view |> element("#email-layout-preview-html") |> render() =~ "Acme"

      view
      |> form("#email-layout-form", layout: %{html_body: "<main>Acme</main>"})
      |> render_submit()

      assert has_element?(view, "#email-layout-form", "must output {{ content }}")
      assert Repo.all(Override) == []

      view |> form("#email-layout-form", layout: %{html_body: layout}) |> render_submit()
      assert %Override{html_body: ^layout, updated_by_id: user_id} = EmailTemplates.get_layout()
      assert user_id == user.id
      assert has_element?(view, "#email-layout-status", "Customized")

      # A template's preview now uses the saved layout.
      {:ok, edit, _html} = live(conn, ~p"/admin/email-templates/accounts:login_link")
      assert edit |> element("#email-template-preview-html") |> render() =~ "Acme"

      view |> element("#reset-email-layout") |> render_click()
      view |> element("#reset-email-layout-dialog-confirm") |> render_click()
      assert EmailTemplates.get_layout() == nil
      assert has_element?(view, "#email-layout-status", "Default")
    end

    test "an unknown key is a 404", %{conn: conn} do
      assert_error_sent 404, fn -> get(conn, ~p"/admin/email-templates/accounts:nope") end
    end
  end
end
