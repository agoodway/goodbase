defmodule GoodBaseWeb.Admin.TemplatesLiveTest do
  use GoodBaseWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias GoodBase.{EmailTemplates, Repo, Templates}
  alias GoodBase.Templates.{Override, Part, Template}

  defmodule CustomPushKind do
    use GoodBase.Templates.Kind

    @impl true
    def key, do: "push"

    @impl true
    def label, do: "Push"

    @impl true
    def plural_label, do: "Push"

    @impl true
    def parts(_template) do
      [
        %Part{name: :title, label: "Title", input: :text, required: true, max_length: 120},
        %Part{name: :body, label: "Body", input: :textarea, rows: 4, required: true}
      ]
    end
  end

  defmodule CustomPreviewComponent do
    use GoodBaseWeb, :html

    def preview(assigns) do
      ~H"""
      <div id="custom-changeset-preview" data-valid={to_string(@changeset.valid?)}>
        {@preview.body}
      </div>
      """
    end
  end

  defmodule CustomPreviewKind do
    use GoodBase.Templates.Kind

    @impl true
    def key, do: "banner"

    @impl true
    def label, do: "Banner"

    @impl true
    def plural_label, do: "Banners"

    @impl true
    def parts(_template),
      do: [%Part{name: :body, label: "Body", input: :textarea, required: true}]

    @impl true
    def preview_component, do: {CustomPreviewComponent, :preview}
  end

  defmodule TestTemplatesSource do
    @behaviour GoodBase.Templates.Source

    @impl true
    def key, do: "test"

    @impl true
    def name, do: "Test product"

    @impl true
    def templates do
      [
        %Template{
          key: "test:otp_sms",
          kind: "sms",
          label: "OTP SMS",
          description: "One-time verification code sent over SMS.",
          defaults: %{body: "Your code is {{ code }}."},
          sample: %{"code" => "482910"}
        },
        %Template{
          key: "test:hero_markdown",
          kind: "component",
          label: "Hero banner",
          description: "Markdown hero copy on the landing page.",
          defaults: %{body: "## Welcome {{ name }}\n\nEnjoy **GoodBase**."},
          sample: %{"name" => "Ada"},
          meta: %{format: :markdown}
        },
        %Template{
          key: "test:plain_component",
          kind: "component",
          label: "Plain text component",
          description: "Plain text copy.",
          defaults: %{body: "Hello {{ name }}"},
          sample: %{"name" => "Ada"},
          meta: %{format: :text}
        },
        %Template{
          key: "test:alert_push",
          kind: "push",
          label: "Alert push",
          description: "Custom kind without a custom preview component.",
          defaults: %{title: "Alert {{ name }}", body: "Detail: {{ detail }}"},
          sample: %{"name" => "Ada", "detail" => "Build passed"}
        },
        %Template{
          key: "test:custom_banner",
          kind: "banner",
          label: "Custom banner",
          description: "Custom kind whose preview_component reads @changeset.",
          defaults: %{body: "Banner {{ name }}"},
          sample: %{"name" => "Ada"}
        }
      ]
    end
  end

  defp flush_emails do
    receive do
      {:email, _} -> flush_emails()
    after
      0 -> :ok
    end
  end

  setup do
    original = Application.get_env(:goodbase, GoodBase.Templates)

    Application.put_env(:goodbase, GoodBase.Templates,
      kinds: [CustomPushKind, CustomPreviewKind],
      sources: [TestTemplatesSource]
    )

    on_exit(fn ->
      if original,
        do: Application.put_env(:goodbase, GoodBase.Templates, original),
        else: Application.delete_env(:goodbase, GoodBase.Templates)
    end)

    :ok
  end

  describe "access" do
    test "signed-out users go to login", %{conn: conn} do
      assert {:error, {:redirect, %{to: "/users/log-in"}}} =
               live(conn, ~p"/admin/templates")
    end

    test "non-superadmins get a 404 on /admin/templates and legacy /admin/email-templates", %{
      conn: conn
    } do
      %{conn: conn} = register_and_log_in_user(%{conn: conn})
      assert_error_sent 404, fn -> get(conn, ~p"/admin/templates/accounts:login_link") end
      assert_error_sent 404, fn -> get(conn, ~p"/admin/email-templates") end
    end
  end

  describe "legacy redirects" do
    setup :register_and_log_in_superadmin

    test "redirects /admin/email-templates* to /admin/templates*", %{conn: conn} do
      conn1 = get(conn, ~p"/admin/email-templates")
      assert redirected_to(conn1) == "/admin/templates?kind=email"

      conn2 = get(conn, ~p"/admin/email-templates/layout")
      assert redirected_to(conn2) == "/admin/templates/layout"

      conn3 = get(conn, ~p"/admin/email-templates/accounts:login_link")
      assert redirected_to(conn3) == ~p"/admin/templates/#{"accounts:login_link"}"
    end
  end

  describe "index and filtering" do
    setup :register_and_log_in_superadmin

    test "lists all kinds, filters by kind tabs, and shows kind index panels appropriately", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, ~p"/admin/templates")

      assert has_element?(view, "#email-layout")
      assert has_element?(view, "#template-accounts-login_link-status", "Default")
      assert has_element?(view, "#template-test-otp_sms")
      assert has_element?(view, "#template-test-hero_markdown")
      assert has_element?(view, "#template-test-alert_push")

      view |> element("#templates-tab-sms") |> render_click()
      refute has_element?(view, "#email-layout")
      assert has_element?(view, "#template-test-otp_sms")
      refute has_element?(view, "#template-accounts-login_link")

      view |> element("#templates-tab-email") |> render_click()
      assert has_element?(view, "#email-layout")
      assert has_element?(view, "#template-accounts-login_link")
      refute has_element?(view, "#template-test-otp_sms")
    end

    test "deletes an orphaned override from the All view", %{conn: conn} do
      Repo.insert!(%Override{key: "gone:old", parts: %{"subject" => "x"}})
      {:ok, view, _html} = live(conn, ~p"/admin/templates")
      assert has_element?(view, "#template-gone-old")

      view |> element("#delete-template-gone-old") |> render_click()
      view |> element("#delete-template-confirm") |> render_click()

      refute has_element?(view, "#template-gone-old")
      refute Enum.any?(Templates.list(), &(&1.override && &1.override.key == "gone:old"))
    end
  end

  describe "email editing and layout" do
    setup :register_and_log_in_superadmin

    test "previews an edit, refuses an unknown variable, saves, and resets", %{
      conn: conn,
      user: user
    } do
      {:ok, view, _html} = live(conn, ~p"/admin/templates/accounts:login_link")

      assert has_element?(view, "#template-kind-tag", "Email")
      assert has_element?(view, "#template-preview-subject", "Log in instructions")
      assert has_element?(view, "#template-preview-html")

      view
      |> form("#template-form", template: %{subject: "Hello {{ user.email }}"})
      |> render_change()

      assert has_element?(view, "#template-preview-subject", "Hello ada@example.com")

      view
      |> form("#template-form", template: %{subject: "Hello {{ user.emial }}"})
      |> render_submit()

      assert has_element?(view, "#template-form", "Undefined variable user.emial")
      assert {:ok, _template, nil} = Templates.get("accounts:login_link")

      view
      |> form("#template-form", template: %{subject: "Hello {{ user.email }}"})
      |> render_submit()

      assert {:ok, _template,
              %Override{parts: %{"subject" => "Hello {{ user.email }}"}} = override} =
               Templates.get("accounts:login_link")

      assert override.updated_by_id == user.id
      assert has_element?(view, "#template-status", "Customized")

      view |> element("#reset-template") |> render_click()
      view |> element("#reset-template-dialog-confirm") |> render_click()

      assert {:ok, _template, nil} = Templates.get("accounts:login_link")
      assert has_element?(view, "#template-status", "Default")
    end

    test "edits the email layout: previews, validates, saves, and resets", %{
      conn: conn,
      user: user
    } do
      {:ok, index, _html} = live(conn, ~p"/admin/templates")
      assert has_element?(index, "#email-layout-status", "Default")

      {:ok, view, _html} =
        index |> element("#email-layout-link") |> render_click() |> follow_redirect(conn)

      layout = "<main><h1>Acme</h1>{{ content }}</main>"
      view |> form("#email-layout-form", layout: %{html_body: layout}) |> render_change()
      assert view |> element("#email-layout-preview-html") |> render() =~ "Acme"

      view
      |> form("#email-layout-form", layout: %{html_body: "<main>Acme</main>"})
      |> render_submit()

      assert has_element?(view, "#email-layout-form", "must output {{ content }}")

      view |> form("#email-layout-form", layout: %{html_body: layout}) |> render_submit()

      assert %Override{parts: %{"html_body" => ^layout}, updated_by_id: user_id} =
               EmailTemplates.get_layout()

      assert user_id == user.id
      assert has_element?(view, "#email-layout-status", "Customized")

      view |> element("#reset-email-layout") |> render_click()
      view |> element("#reset-email-layout-dialog-confirm") |> render_click()
      assert EmailTemplates.get_layout() == nil
    end

    test "an unknown key is a 404", %{conn: conn} do
      assert_error_sent 404, fn -> get(conn, ~p"/admin/templates/accounts:nope") end
    end
  end

  describe "SMS, component, and custom kind editing" do
    setup :register_and_log_in_superadmin

    test "SMS editor previews message bubble without phantom whitespace and shows GSM-7/UCS-2 status badge",
         %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/admin/templates/test:otp_sms")

      assert has_element?(view, "#template-kind-tag", "SMS")
      assert has_element?(view, "#template-preview-sms", "Your code is 482910.")

      assert view |> element("#template-preview-sms span") |> render() =~
               ">Your code is 482910.</span>"

      assert has_element?(view, "#template-preview-sms-encoding", "GSM-7")
      assert has_element?(view, "#template-preview-sms-segments", "1 ")

      view
      |> form("#template-form", template: %{body: "Code {{ code }} 🔐"})
      |> render_change()

      assert has_element?(view, "#template-preview-sms", "Code 482910 🔐")
      assert has_element?(view, "#template-preview-sms-encoding.status-badge-error", "UCS-2")
    end

    test "component editor renders Markdown prose, sanitized HTML tab, plain text without phantom whitespace, and strips scripts",
         %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/admin/templates/test:hero_markdown")

      assert has_element?(view, "#template-kind-tag", "Component")
      assert has_element?(view, "#template-format-tag", "Markdown")
      assert has_element?(view, "#template-preview-component h2", "Welcome Ada")

      view
      |> form("#template-form",
        template: %{body: "## Hi {{ name }}\n\n<script>alert('xss')</script>Safe"}
      )
      |> render_change()

      assert has_element?(view, "#template-preview-component h2", "Hi Ada")
      refute render(view) =~ "alert('xss')"
      assert has_element?(view, "#template-preview-html-source", "<h2>Hi Ada</h2>")

      {:ok, text_view, _html} = live(conn, ~p"/admin/templates/test:plain_component")
      assert text_view |> element("#template-preview-component") |> render() =~ ">Hello Ada</div>"
    end

    test "custom kind without preview_component uses the generic default preview", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/admin/templates/test:alert_push")

      assert has_element?(view, "#template-kind-tag", "Push")
      assert has_element?(view, "#template-preview-default")
      assert has_element?(view, "#template-preview-part-title", "Alert Ada")
      assert has_element?(view, "#template-preview-part-body", "Detail: Build passed")
    end

    test "custom preview_component receives @changeset alongside template, kind, and preview", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, ~p"/admin/templates/test:custom_banner")

      assert has_element?(view, "#custom-changeset-preview[data-valid='true']", "Banner Ada")

      view
      |> form("#template-form", template: %{body: "Hi {{ missing_var }}"})
      |> render_change()

      assert has_element?(view, "#custom-changeset-preview[data-valid='false']")
    end
  end

  describe "editable preview sample data" do
    setup :register_and_log_in_superadmin

    test "updates live preview and test email, validates JSON, renders textarea hint, resets sample, and keeps Save strict",
         %{conn: conn, user: user} do
      {:ok, view, _html} = live(conn, ~p"/admin/templates/accounts:login_link")

      refute has_element?(view, "#reset-sample-data")
      assert has_element?(view, "#template-sample-json-hint", "Edit values to preview edge cases")

      assert has_element?(
               view,
               "#template-sample-json[aria-describedby*='template-sample-json-hint']"
             )

      custom_json =
        Jason.encode!(%{
          "user" => %{"email" => "grace@navy.mil"},
          "url" => "https://example.com/custom-link",
          "extra_preview_only" => "preview-val"
        })

      view
      |> form("#template-sample-form", sample: %{json: custom_json})
      |> render_change()

      assert has_element?(view, "#reset-sample-data")
      assert has_element?(view, "#template-preview-text", "grace@navy.mil")
      assert has_element?(view, "#template-preview-text", "https://example.com/custom-link")

      flush_emails()
      view |> element("#send-test-template") |> render_click()

      assert_received {:email, email}
      assert email.to == [{"", user.email}]
      assert email.text_body =~ "grace@navy.mil"
      assert email.text_body =~ "https://example.com/custom-link"

      view
      |> form("#template-form", template: %{subject: "Hi {{ extra_preview_only }}"})
      |> render_submit()

      assert has_element?(view, "#template-form", "Undefined variable extra_preview_only")
      assert {:ok, _template, nil} = Templates.get("accounts:login_link")

      view
      |> form("#template-sample-form", sample: %{json: "{not json"})
      |> render_change()

      assert has_element?(view, "#template-sample-form", "Invalid JSON")
      assert has_element?(view, "#template-preview-text", "grace@navy.mil")

      view
      |> form("#template-sample-form", sample: %{json: "[1, 2, 3]"})
      |> render_change()

      assert has_element?(view, "#template-sample-form", "Sample data must be a JSON object.")

      view |> element("#reset-sample-data") |> render_click()

      refute has_element?(view, "#reset-sample-data")
      assert has_element?(view, "#template-preview-text", "ada@example.com")
    end

    test "editing preview sample JSON to {} on notifications:immediate does not crash LiveView",
         %{
           conn: conn
         } do
      {:ok, view, _html} = live(conn, ~p"/admin/templates/notifications:immediate")

      view
      |> form("#template-sample-form", sample: %{json: "{}"})
      |> render_change()

      assert has_element?(view, "#template-preview-subject")
      assert has_element?(view, "#reset-sample-data")
    end
  end
end
