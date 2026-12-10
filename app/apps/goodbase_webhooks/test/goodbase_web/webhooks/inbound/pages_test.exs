defmodule GoodBaseWeb.Webhooks.Inbound.PagesTest do
  use GoodBase.WebhooksWebCase

  import Ecto.Query
  import GoodBase.InboundWebhooksFixtures

  alias GoodBase.Repo
  alias GoodBase.Webhooks.Inbound.{Attempt, Endpoint}

  defmodule ConfigurablePageHandler do
    use GoodBase.Webhooks.Inbound.Handler,
      key: "configurable_page",
      name: "Configurable Page",
      verifier: :configurable

    @impl true
    def handle_event(_event), do: :ok
  end

  setup do
    prev = Application.get_env(:goodbase_webhooks, GoodBase.Webhooks.Inbound)

    Application.put_env(:goodbase_webhooks, GoodBase.Webhooks.Inbound,
      handlers: [GoodBase.Webhooks.Inbound.Example, ConfigurablePageHandler]
    )

    on_exit(fn ->
      case prev do
        nil -> Application.delete_env(:goodbase_webhooks, GoodBase.Webhooks.Inbound)
        val -> Application.put_env(:goodbase_webhooks, GoodBase.Webhooks.Inbound, val)
      end
    end)

    %{superadmin: superadmin_fixture(), regular_user: user_fixture()}
  end

  test "returns 404 for non-superadmin users", %{conn: conn, regular_user: user} do
    assert_error_sent 404, fn ->
      conn |> log_in_user(user) |> get("/admin/inbound-webhooks")
    end
  end

  test "creates endpoints with generated or pasted secret and shows secret once", %{
    conn: conn,
    superadmin: superadmin
  } do
    conn = log_in_user(conn, superadmin)
    {:ok, view, _html} = live(conn, "/admin/inbound-webhooks")

    assert has_element?(view, "#inbound-endpoints-empty")

    view |> element("#new-inbound-endpoint") |> render_click()
    assert has_element?(view, "#inbound-endpoint-form")

    view
    |> form("#inbound-endpoint-form", %{
      "endpoint" => %{"handler" => "example", "name" => "My Receiver"}
    })
    |> render_submit()

    assert has_element?(view, "#inbound-secret-modal")
    [endpoint] = Repo.all(Endpoint)
    assert render(view) =~ endpoint.secret
    assert render(view) =~ "/webhooks/in/#{endpoint.token}"

    # Dismissing the modal removes the secret from the page.
    render_click(view, "dismiss_secret", %{})
    refute has_element?(view, "#inbound-secret-modal")
    refute render(view) =~ endpoint.secret

    # Paste mode validates and creates with provided secret.
    view |> element("#new-inbound-endpoint") |> render_click()

    view
    |> form("#inbound-endpoint-form", %{
      "endpoint" => %{"handler" => "example", "secret_mode" => "paste"}
    })
    |> render_change()

    assert has_element?(view, "#inbound-pasted-secret")

    view
    |> form("#inbound-endpoint-form", %{
      "endpoint" => %{
        "handler" => "example",
        "name" => "Pasted Receiver",
        "secret_mode" => "paste",
        "secret" => "invalid-secret"
      }
    })
    |> render_change()

    assert render(view) =~ "whsec_"

    pasted = Endpoint.new_secret(:standard_webhooks)

    view
    |> form("#inbound-endpoint-form", %{
      "endpoint" => %{
        "handler" => "example",
        "name" => "Pasted Receiver",
        "secret_mode" => "paste",
        "secret" => pasted
      }
    })
    |> render_submit()

    assert has_element?(view, "#inbound-secret-modal")
    assert render(view) =~ pasted
  end

  test "shows auth fields for configurable handlers", %{conn: conn, superadmin: superadmin} do
    conn = log_in_user(conn, superadmin)
    {:ok, view, _html} = live(conn, "/admin/inbound-webhooks/new")

    refute has_element?(view, "#inbound-auth-fields")

    view
    |> form("#inbound-endpoint-form", %{"endpoint" => %{"handler" => "configurable_page"}})
    |> render_change()

    assert has_element?(view, "#inbound-auth-fields")

    view
    |> form("#inbound-endpoint-form", %{
      "endpoint" => %{"handler" => "configurable_page", "auth_type" => "hmac_sha256"}
    })
    |> render_change()

    assert has_element?(view, "#inbound-auth-header")
  end

  test "manages endpoint, filters events with LiveFilter, inspects, replays, and deletes", %{
    conn: conn,
    superadmin: superadmin
  } do
    ep = inbound_endpoint_fixture(name: "Primary Hook")

    ev_ok =
      inbound_event_fixture(ep,
        status: :processed,
        event_type: "example:ping",
        external_id: "ext_1",
        raw_body: ~s|{"ok":true}|
      )

    ev_fail =
      inbound_event_fixture(ep,
        status: :failed,
        event_type: "example:fail",
        external_id: "ext_2",
        last_error: "boom"
      )

    Repo.insert!(%Attempt{
      event_id: ev_fail.id,
      attempted_at: DateTime.utc_now(),
      outcome: :failed,
      duration_ms: 12,
      error: "boom"
    })

    conn = log_in_user(conn, superadmin)
    {:ok, view, _html} = live(conn, "/admin/inbound-webhooks/#{ep.id}")

    assert has_element?(view, "#open-inbound-event-#{ev_ok.id}")
    assert has_element?(view, "#open-inbound-event-#{ev_fail.id}")

    # Filter by status=failed via URL (and verify unoffered operator is ignored safely).
    {:ok, filtered_view, _html} =
      live(conn, "/admin/inbound-webhooks/#{ep.id}?status=eq.failed&event_type=gt.weird")

    refute has_element?(filtered_view, "#open-inbound-event-#{ev_ok.id}")
    assert has_element?(filtered_view, "#open-inbound-event-#{ev_fail.id}")

    # Open event sheet and replay.
    filtered_view |> element("#open-inbound-event-#{ev_fail.id}") |> render_click()
    assert has_element?(filtered_view, "#inbound-event-sheet")
    assert render(filtered_view) =~ "boom"

    before =
      Repo.aggregate(
        from(r in "runs", prefix: "pgflow", where: r.flow_slug == "webhook_inbound_process"),
        :count
      )

    filtered_view |> element("#replay-inbound-event") |> render_click()

    assert Repo.aggregate(
             from(r in "runs", prefix: "pgflow", where: r.flow_slug == "webhook_inbound_process"),
             :count
           ) == before + 1

    # Disable, reveal, rotate, and delete.
    view |> element("#inbound-disable") |> render_click()
    assert has_element?(view, "#inbound-disabled-notice")

    view |> element("#inbound-reveal") |> render_click()
    assert has_element?(view, "#inbound-secret-modal")
    assert render(view) =~ ep.secret
    view |> element("#dismiss-inbound-secret") |> render_click()

    view |> element("#inbound-rotate") |> render_click()
    assert has_element?(view, "#inbound-rotate-modal")

    view
    |> form("#inbound-rotate-form", %{
      "rotate" => %{"mode" => "generate", "overlap_hours" => "24"}
    })
    |> render_submit()

    assert has_element?(view, "#inbound-secret-modal")
    assert has_element?(view, "#inbound-previous-secret")
    view |> element("#dismiss-inbound-secret") |> render_click()

    view |> element("#inbound-delete") |> render_click()
    assert has_element?(view, "#inbound-delete-dialog")

    {:ok, _list_view, html} =
      view
      |> element("#inbound-delete-dialog button[phx-click='delete']")
      |> render_click()
      |> follow_redirect(conn, "/admin/inbound-webhooks")

    assert html =~ "Endpoint deleted."
    refute Repo.get(Endpoint, ep.id)
  end

  test "renders an unknown-handler notice cleanly when a handler leaves config", %{
    conn: conn,
    superadmin: superadmin
  } do
    ep = inbound_endpoint_fixture(name: "Orphaned", handler: "gone_handler")
    conn = log_in_user(conn, superadmin)
    {:ok, view, _html} = live(conn, "/admin/inbound-webhooks/#{ep.id}")

    assert has_element?(view, "#inbound-unknown-handler-notice")
  end
end
