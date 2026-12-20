defmodule GoodBaseWeb.Webhooks.PagesTest do
  use GoodBase.WebhooksWebCase

  import Ecto.Query

  alias GoodBase.Repo
  alias GoodBase.Webhooks
  alias GoodBase.Webhooks.{Attempt, Delivery, Endpoint}

  @url "https://93.184.215.14/hook"

  setup %{conn: conn} do
    account = account_fixture()
    admin = member_with_permissions(account, ["webhooks:view", "webhooks:manage"])
    viewer = member_with_permissions(account, ["webhooks:view"])
    base = "/dashboard/accounts/#{account.slug}/webhooks"
    %{conn: conn, account: account, admin: admin, viewer: viewer, base: base}
  end

  defp endpoint_in(account) do
    endpoint_fixture(account, url: @url, event_types: ["example:*"])
  end

  test "a member without webhooks:view is sent away", %{conn: conn, account: account, base: base} do
    nobody = member_with_permissions(account, [])
    assert {:error, {:redirect, _}} = live(log_in_user(conn, nobody), base)
  end

  test "a viewer sees endpoints and deliveries but no controls", ctx do
    endpoint = endpoint_in(ctx.account)
    {:ok, _} = Webhooks.emit(ctx.account.id, "example:ping", %{})
    conn = log_in_user(ctx.conn, ctx.viewer)

    {:ok, index, _html} = live(conn, ctx.base)
    assert has_element?(index, "#webhook-endpoints-#{endpoint.id}")
    refute has_element?(index, "#new-webhook-endpoint")

    {:ok, show, _html} = live(conn, "#{ctx.base}/#{endpoint.id}")
    assert has_element?(show, "#webhook-deliveries [id^='delivery-']")

    for id <-
          ~w(webhook-edit webhook-send-test webhook-disable webhook-delete webhook-reveal webhook-rotate) do
      refute has_element?(show, "##{id}"), id
    end
  end

  test "an admin adds an endpoint and sees its secret once", ctx do
    conn = log_in_user(ctx.conn, ctx.admin)
    {:ok, view, _html} = live(conn, "#{ctx.base}/new")

    view
    |> form("#webhook-endpoint-form",
      endpoint: %{url: @url, description: "Orders", event_types: ["", "example:*"]}
    )
    |> render_submit()

    endpoint = Repo.get_by!(Endpoint, account_id: ctx.account.id)
    assert endpoint.event_types == ["example:*"]
    assert has_element?(view, "#webhook-new-secret[value='#{endpoint.secret}']")

    view |> element("#webhook-secret-modal button[aria-label=close]") |> render_click()
    refute render(view) =~ endpoint.secret

    # "Done" goes to the new endpoint's page, which does not show the secret.
    {:ok, show, _html} = live(log_in_user(ctx.conn, ctx.admin), "#{ctx.base}/#{endpoint.id}")
    refute render(show) =~ endpoint.secret
  end

  test "a private URL is refused in the form", ctx do
    {:ok, view, _html} = live(log_in_user(ctx.conn, ctx.admin), "#{ctx.base}/new")

    html =
      view
      |> form("#webhook-endpoint-form",
        endpoint: %{url: "https://10.0.0.1/x", event_types: ["", "example:*"]}
      )
      |> render_submit()

    assert html =~ "must be a public address"
    assert Repo.aggregate(Endpoint, :count) == 0
  end

  test "a forged rotate from a viewer changes nothing", ctx do
    endpoint = endpoint_in(ctx.account)
    {:ok, view, _html} = live(log_in_user(ctx.conn, ctx.viewer), "#{ctx.base}/#{endpoint.id}")

    assert render_hook(view, "rotate", %{}) =~ "You do not have permission"
    assert Repo.reload!(endpoint).secret == endpoint.secret
  end

  test "an admin reveals and rotates the secret", ctx do
    endpoint = endpoint_in(ctx.account)
    {:ok, view, _html} = live(log_in_user(ctx.conn, ctx.admin), "#{ctx.base}/#{endpoint.id}")

    view |> element("#webhook-reveal") |> render_click()
    assert has_element?(view, "#webhook-secret[value='#{endpoint.secret}']")
    view |> element("#dismiss-webhook-secret") |> render_click()

    view |> element("#webhook-rotate") |> render_click()
    view |> element("#webhook-rotate-dialog button", "Rotate secret") |> render_click()

    rotated = Repo.reload!(endpoint)
    refute rotated.secret == endpoint.secret
    assert has_element?(view, "#webhook-secret[value='#{rotated.secret}']")
    assert has_element?(view, "#webhook-previous-secret")
  end

  test "filters the log in the URL and ignores operators it does not offer", ctx do
    endpoint = endpoint_in(ctx.account)
    {:ok, ok_event} = Webhooks.emit(ctx.account.id, "example:ping", %{})
    {:ok, _} = Webhooks.emit(ctx.account.id, "example:order_paid", %{})
    ok = Repo.get_by!(Delivery, event_id: ok_event.id)
    Repo.update_all(from(d in Delivery, where: d.id == ^ok.id), set: [status: :succeeded])

    conn = log_in_user(ctx.conn, ctx.admin)
    path = "#{ctx.base}/#{endpoint.id}"

    {:ok, view, _html} = live(conn, "#{path}?status=eq.succeeded")
    assert has_element?(view, "#delivery-#{ok.id}")

    assert view
           |> element("#webhook-deliveries")
           |> render()
           |> String.split("delivery-status-")
           |> length() == 2

    {:ok, view, _html} = live(conn, "#{path}?type=eq.example:order_paid")
    refute has_element?(view, "#delivery-#{ok.id}")

    # An operator the bar does not offer is dropped, not applied or raised on.
    {:ok, view, _html} =
      live(conn, "#{path}?status=in.(failed,succeeded)&since=lt.2000-01-01T00:00:00")

    assert has_element?(view, "#delivery-#{ok.id}")
  end

  test "opens a delivery with its attempts and redelivers it", ctx do
    endpoint = endpoint_in(ctx.account)
    {:ok, event} = Webhooks.emit(ctx.account.id, "example:ping", %{"hello" => "there"})
    delivery = Repo.get_by!(Delivery, event_id: event.id)

    Repo.insert!(%Attempt{
      delivery_id: delivery.id,
      attempted_at: DateTime.utc_now(),
      status_code: 500,
      duration_ms: 12,
      response_body: "boom"
    })

    {:ok, view, _html} = live(log_in_user(ctx.conn, ctx.admin), "#{ctx.base}/#{endpoint.id}")
    view |> element("#open-delivery-#{delivery.id}") |> render_click()

    assert_patch(view, "#{ctx.base}/#{endpoint.id}/deliveries/#{delivery.id}")
    assert has_element?(view, "#delivery-attempts", "HTTP 500")
    assert has_element?(view, "#delivery-payload", "there")

    assert view |> element("#redeliver-delivery") |> render_click() =~ "Redelivery queued"

    assert Repo.exists?(
             from r in "runs",
               prefix: "pgflow",
               where: r.flow_slug == "webhook_deliver",
               where: fragment("? = ?", r.input, ^%{"ids" => [delivery.id], "manual" => true})
           )
  end

  test "a test send shows in the log with the test badge", ctx do
    endpoint = endpoint_in(ctx.account)
    {:ok, view, _html} = live(log_in_user(ctx.conn, ctx.admin), "#{ctx.base}/#{endpoint.id}")

    view |> element("#webhook-send-test") |> render_click()
    view |> form("#webhook-test-form", test: %{type: "example:ping"}) |> render_submit()

    delivery = Repo.get_by!(Delivery, endpoint_id: endpoint.id)
    assert has_element?(view, "#delivery-#{delivery.id}", "Test")
  end

  test "turning an endpoint off and on", ctx do
    endpoint = endpoint_in(ctx.account)
    {:ok, view, _html} = live(log_in_user(ctx.conn, ctx.admin), "#{ctx.base}/#{endpoint.id}")

    view |> element("#webhook-disable") |> render_click()
    assert has_element?(view, "#webhook-disabled-notice")
    refute Repo.reload!(endpoint).enabled

    view |> element("#webhook-enable") |> render_click()
    refute has_element?(view, "#webhook-disabled-notice")
    assert Repo.reload!(endpoint).enabled
  end

  test "another account's endpoint is not found", ctx do
    other = endpoint_in(account_fixture())

    assert {:error, {:live_redirect, %{to: to}}} =
             live(log_in_user(ctx.conn, ctx.admin), "#{ctx.base}/#{other.id}")

    assert to == ctx.base
  end
end
