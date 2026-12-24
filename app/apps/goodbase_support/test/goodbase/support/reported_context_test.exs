defmodule GoodBase.Support.ReportedContextTest do
  use GoodBase.Support.DataCase, async: false

  import GoodBase.SupportFixtures

  alias GoodBase.Storage
  alias GoodBase.Support.{Message, ReportedContext, TicketEntry}
  alias GoodBase.Support.Storage.Attachments

  defmodule CustomFormatter do
    def format(%{raw_path: "/dashboard/accounts/" <> rest} = data) do
      case String.split(rest, "/", trim: true) do
        [_slug, "projects", proj_key] ->
          %{
            path: "/dashboard/accounts/:account_slug/projects/#{proj_key}",
            label: "Project #{proj_key}"
          }

        _ ->
          %{path: data.path, label: data.label}
      end
    end

    def format(data), do: %{path: data.path, label: data.label}
  end

  setup do
    keys = [:safe_query_params, :safe_route_params, :page_context_formatter]
    prev = Enum.map(keys, &{&1, Application.fetch_env(:goodbase_support, &1)})

    on_exit(fn ->
      Enum.each(prev, fn
        {k, {:ok, v}} -> Application.put_env(:goodbase_support, k, v)
        {k, :error} -> Application.delete_env(:goodbase_support, k)
      end)
    end)

    Enum.each(keys, &Application.delete_env(:goodbase_support, &1))
    :ok
  end

  describe "sanitize_path/2" do
    test "drops query strings and fragments by default and normalizes account slugs, IDs, and tokens" do
      uuid = Ecto.UUID.generate()

      assert ReportedContext.sanitize_path("/dashboard/accounts/acme-corp/billing?tab=cards#top") ==
               "/dashboard/accounts/:account_slug/billing"

      assert ReportedContext.sanitize_path(
               "/dashboard/accounts/acme-corp/support/tickets/#{uuid}"
             ) ==
               "/dashboard/accounts/:account_slug/support/tickets/:id"

      assert ReportedContext.sanitize_path("/orders/12345/items/678") ==
               "/orders/:id/items/:id"

      assert ReportedContext.sanitize_path("/users/log-in/magic-secret-token") ==
               "/users/log-in/:token"

      assert ReportedContext.sanitize_path("/storage/files/signed.token.value") ==
               "/storage/files/:token"

      assert ReportedContext.sanitize_path("/webhooks/in/whin_abc123xyz") ==
               "/webhooks/in/:token"

      assert ReportedContext.sanitize_path("https://app.example.com/pricing?utm=secret#faq") ==
               "/pricing"
    end

    test "preserves explicitly allowlisted query params and route params" do
      Application.put_env(:goodbase_support, :safe_query_params, ["tab"])
      Application.put_env(:goodbase_support, :safe_route_params, [:account_slug])

      assert ReportedContext.sanitize_path(
               "/dashboard/accounts/acme-corp/billing",
               query: "?tab=invoices&secret=dropme"
             ) == "/dashboard/accounts/acme-corp/billing?tab=invoices"
    end

    test "supports product-level :page_context_formatter customization" do
      Application.put_env(:goodbase_support, :page_context_formatter, CustomFormatter)

      snap =
        ReportedContext.build_page_snapshot(%{
          path: "/dashboard/accounts/acme-corp/projects/apollo",
          title: "Apollo · #{GoodBaseWeb.Brand.name()}"
        })

      assert snap.path == "/dashboard/accounts/:account_slug/projects/apollo"
      assert snap.label == "Project apollo"
    end
  end

  describe "normalize_page_label/2 and sanitize_location/1" do
    test "strips brand suffix and falls back cleanly from sanitized paths" do
      brand = GoodBaseWeb.Brand.name()

      assert ReportedContext.normalize_page_label("Billing settings · #{brand}", "/billing") ==
               "Billing settings"

      assert ReportedContext.normalize_page_label(
               nil,
               "/dashboard/accounts/:account_slug/service-accounts"
             ) == "Service accounts"

      assert ReportedContext.normalize_page_label("", "/") == "Home"
    end

    test "keeps plain location text and sanitizes pasted URLs" do
      assert ReportedContext.sanitize_location("  Billing settings  ") == "Billing settings"

      assert ReportedContext.sanitize_location(
               "https://app.example.com/dashboard/accounts/acme/billing?secret=123#cards"
             ) == "/dashboard/accounts/:account_slug/billing"
    end
  end

  describe "parse_user_agent/1" do
    test "extracts browser and OS family without storing raw UA strings" do
      chrome_mac =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"

      edge_win =
        "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36 Edg/131.0.0.0"

      safari_ios =
        "Mozilla/5.0 (iPhone; CPU iPhone OS 18_1 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.1 Mobile/15E148 Safari/604.1"

      firefox_linux =
        "Mozilla/5.0 (X11; Linux x86_64; rv:132.0) Gecko/20100101 Firefox/132.0"

      assert ReportedContext.parse_user_agent(chrome_mac) == %{
               "browser" => "Chrome",
               "os" => "macOS"
             }

      assert ReportedContext.parse_user_agent(edge_win) == %{
               "browser" => "Edge",
               "os" => "Windows"
             }

      assert ReportedContext.parse_user_agent(safari_ios) == %{
               "browser" => "Safari",
               "os" => "iOS"
             }

      assert ReportedContext.parse_user_agent(firefox_linux) == %{
               "browser" => "Firefox",
               "os" => "Linux"
             }

      assert ReportedContext.parse_user_agent(nil) == %{}
    end
  end

  describe "resolve_account_roles/2" do
    test "resolves server-side roles for the affected account and returns empty for non-members" do
      %{account: account, user: admin} = scoped_member_fixture(:admin)
      %{account: other_account} = scoped_member_fixture(:owner)

      assert ReportedContext.resolve_account_roles(admin, account) == ["Admin"]
      assert ReportedContext.resolve_account_roles(admin, other_account) == []
      assert ReportedContext.resolve_account_roles(admin, nil) == []
    end
  end

  describe "present_public_message_attachments/1 and attachment_fallback_body/1" do
    test "signs URLs for public support attachments, refuses internal messages and non-support uploaders" do
      %{scope: member_scope} = scoped_member_fixture(:owner)

      {:ok, support_file} =
        Storage.upload_unscoped_file(Attachments, %{
          binary: "%PDF-1.4\nhello",
          filename: "guide.pdf",
          content_type: "application/pdf"
        })

      {:ok, unrelated_file} =
        Storage.upload_file(member_scope, "general", %{
          binary: "private doc",
          filename: "secret.txt",
          content_type: "text/plain"
        })

      public_msg = %Message{
        visibility: :public,
        metadata: %{
          "attachments" => [
            ReportedContext.format_attachment(support_file),
            ReportedContext.format_attachment(unrelated_file)
          ]
        }
      }

      assert [presented] = ReportedContext.present_public_message_attachments(public_msg)
      assert presented.id == support_file.id
      assert presented.filename == "guide.pdf"
      refute presented.image?
      assert is_binary(presented.url) and String.starts_with?(presented.url, "/storage/files/")

      internal_msg = %Message{public_msg | visibility: :internal}
      assert ReportedContext.present_public_message_attachments(internal_msg) == []

      public_entry = %TicketEntry{
        visibility: :public,
        metadata: public_msg.metadata
      }

      assert [entry_att] = ReportedContext.present_public_ticket_entry_attachments(public_entry)
      assert entry_att.id == support_file.id
      assert is_binary(entry_att.url)

      internal_entry = %TicketEntry{public_entry | visibility: :internal}
      assert ReportedContext.present_public_ticket_entry_attachments(internal_entry) == []
    end

    test "builds accurate fallback copy for screenshots and general files" do
      img = %{"content_type" => "image/png"}
      pdf = %{"content_type" => "application/pdf"}

      assert ReportedContext.attachment_fallback_body([img]) == "Attached a screenshot."
      assert ReportedContext.attachment_fallback_body([img, img]) == "Attached 2 screenshots."
      assert ReportedContext.attachment_fallback_body([pdf]) == "Attached a file."
      assert ReportedContext.attachment_fallback_body([img, pdf]) == "Attached 2 files."
    end
  end
end
