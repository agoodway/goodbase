defmodule GoodBaseWeb.Webhooks.Inbound.AccountPagesTest do
  use GoodBase.WebhooksWebCase

  import Ecto.Query
  import GoodBase.InboundWebhooksFixtures

  alias GoodBase.{Accounts, Authorization, Repo}
  alias GoodBase.Accounts.Impersonation
  alias GoodBase.Webhooks.Inbound.{Attempt, Endpoint}

  defmodule InstallOnlyPageHandler do
    use GoodBase.Webhooks.Inbound.Handler,
      key: "install_only_page",
      name: "Install Only Page",
      scope: :installation

    @impl true
    def handle_event(_event), do: :ok
  end

  defmodule AccountConfigurablePageHandler do
    use GoodBase.Webhooks.Inbound.Handler,
      key: "acct_configurable_page",
      name: "Account Configurable Page",
      scope: :account,
      verifier: :configurable

    @impl true
    def handle_event(_event), do: :ok
  end

  defmodule WithdrawnPageHandler do
    use GoodBase.Webhooks.Inbound.Handler,
      key: "acct_configurable_page",
      name: "Account Configurable Page (Withdrawn)",
      scope: :installation,
      verifier: :configurable

    @impl true
    def handle_event(_event), do: :ok
  end

  setup do
    prev = Application.get_env(:goodbase_webhooks, GoodBase.Webhooks.Inbound)

    Application.put_env(:goodbase_webhooks, GoodBase.Webhooks.Inbound,
      handlers: [
        GoodBase.Webhooks.Inbound.Example,
        InstallOnlyPageHandler,
        AccountConfigurablePageHandler
      ]
    )

    on_exit(fn ->
      case prev do
        nil -> Application.delete_env(:goodbase_webhooks, GoodBase.Webhooks.Inbound)
        val -> Application.put_env(:goodbase_webhooks, GoodBase.Webhooks.Inbound, val)
      end
    end)

    account_a = account_fixture()
    account_b = account_fixture()

    owner_a = user_fixture()
    account_user_fixture(owner_a, account_a, :owner)

    viewer_a = member_with_permissions(account_a, ["inbound_webhooks:view"])
    outbound_only_a = member_with_permissions(account_a, ["webhooks:view", "webhooks:manage"])

    %{
      account_a: account_a,
      account_b: account_b,
      owner_a: owner_a,
      viewer_a: viewer_a,
      outbound_only_a: outbound_only_a,
      base_a: "/dashboard/accounts/#{account_a.slug}/webhooks/inbound"
    }
  end

  test "coexists with outbound /webhooks routes and denies outbound-only members", %{
    conn: conn,
    account_a: account_a,
    owner_a: owner_a,
    outbound_only_a: outbound_only_a,
    base_a: base_a
  } do
    # Outbound-only member can open outbound /webhooks, but is denied /webhooks/inbound.
    outbound_conn = log_in_user(conn, outbound_only_a)

    assert {:ok, _view, _html} =
             live(outbound_conn, "/dashboard/accounts/#{account_a.slug}/webhooks")

    assert {:error, {:redirect, %{to: "/dashboard/accounts/" <> _}}} =
             live(outbound_conn, base_a)

    # Owner can open both outbound and inbound pages.
    owner_conn = log_in_user(build_conn(), owner_a)

    assert {:ok, _view, _html} =
             live(owner_conn, "/dashboard/accounts/#{account_a.slug}/webhooks")

    assert {:ok, _view, _html} = live(owner_conn, base_a)
  end

  test "creates endpoints from account-eligible handlers only, shows secret once, and manages events",
       %{conn: conn, owner_a: owner_a, base_a: base_a} do
    conn = log_in_user(conn, owner_a)
    {:ok, view, _html} = live(conn, base_a)

    assert has_element?(view, "#account-inbound-endpoints-empty")

    view |> element("#new-account-inbound-endpoint") |> render_click()
    assert has_element?(view, "#account-inbound-endpoint-form")
    form_html = render(view)
    assert form_html =~ "example"
    assert form_html =~ "acct_configurable_page"
    refute form_html =~ "install_only_page"

    view
    |> form("#account-inbound-endpoint-form", %{
      "endpoint" => %{"handler" => "example", "name" => "Account Receiver"}
    })
    |> render_submit()

    assert has_element?(view, "#account-inbound-secret-modal")
    [ep] = Repo.all(Endpoint)
    assert render(view) =~ ep.secret
    assert render(view) =~ "/webhooks/in/#{ep.token}"

    render_click(view, "dismiss_secret", %{})
    refute has_element?(view, "#account-inbound-secret-modal")
    refute render(view) =~ ep.secret

    # Add events and open detail page.
    ev_ok =
      inbound_event_fixture(ep,
        status: :processed,
        event_type: "example:ping",
        external_id: "acct_ext_1",
        raw_body: ~s|{"ok":true}|
      )

    ev_fail =
      inbound_event_fixture(ep,
        status: :failed,
        event_type: "example:fail",
        external_id: "acct_ext_2",
        last_error: "failed processing"
      )

    Repo.insert!(%Attempt{
      event_id: ev_fail.id,
      attempted_at: DateTime.utc_now(),
      outcome: :failed,
      duration_ms: 9,
      error: "failed processing"
    })

    {:ok, detail_view, _html} = live(conn, "#{base_a}/#{ep.id}")
    assert has_element?(detail_view, "#open-account-inbound-event-#{ev_ok.id}")
    assert has_element?(detail_view, "#open-account-inbound-event-#{ev_fail.id}")

    # Filter via LiveFilter URL params.
    {:ok, filtered_view, _html} =
      live(conn, "#{base_a}/#{ep.id}?status=eq.failed&event_type=gt.ignored")

    refute has_element?(filtered_view, "#open-account-inbound-event-#{ev_ok.id}")
    assert has_element?(filtered_view, "#open-account-inbound-event-#{ev_fail.id}")

    # Open event sheet and replay.
    filtered_view |> element("#open-account-inbound-event-#{ev_fail.id}") |> render_click()
    assert has_element?(filtered_view, "#account-inbound-event-sheet")
    assert render(filtered_view) =~ "failed processing"

    before =
      Repo.aggregate(
        from(r in "runs", prefix: "pgflow", where: r.flow_slug == "webhook_inbound_process"),
        :count
      )

    filtered_view |> element("#replay-account-inbound-event") |> render_click()

    assert Repo.aggregate(
             from(r in "runs", prefix: "pgflow", where: r.flow_slug == "webhook_inbound_process"),
             :count
           ) == before + 1

    # Reveal, rotate, disable, and delete.
    detail_view |> element("#account-inbound-reveal") |> render_click()
    assert has_element?(detail_view, "#account-inbound-secret-modal")
    assert render(detail_view) =~ ep.secret
    detail_view |> element("#dismiss-account-inbound-secret") |> render_click()

    detail_view |> element("#account-inbound-rotate") |> render_click()
    assert has_element?(detail_view, "#account-inbound-rotate-modal")

    detail_view
    |> form("#account-inbound-rotate-form", %{
      "rotate" => %{"mode" => "generate", "overlap_hours" => "24"}
    })
    |> render_submit()

    assert has_element?(detail_view, "#account-inbound-secret-modal")
    assert has_element?(detail_view, "#account-inbound-previous-secret")
    detail_view |> element("#dismiss-account-inbound-secret") |> render_click()

    detail_view |> element("#account-inbound-disable") |> render_click()
    assert has_element?(detail_view, "#account-inbound-disabled-notice")

    detail_view |> element("#account-inbound-delete") |> render_click()
    assert has_element?(detail_view, "#account-inbound-delete-dialog")

    {:ok, _index_view, html} =
      detail_view
      |> element("#account-inbound-delete-dialog button[phx-click='delete']")
      |> render_click()
      |> follow_redirect(conn, base_a)

    assert html =~ "Endpoint deleted."
    refute Repo.get(Endpoint, ep.id)
  end

  test "view-only member can inspect events but cannot reveal secrets, mutate, or replay", %{
    conn: conn,
    account_a: account_a,
    viewer_a: viewer_a,
    base_a: base_a
  } do
    ep = inbound_endpoint_fixture(account_id: account_a.id, handler: "example", name: "ReadOnly")
    ev = inbound_event_fixture(ep, status: :processed)

    conn = log_in_user(conn, viewer_a)
    {:ok, index_view, _html} = live(conn, base_a)
    refute has_element?(index_view, "#new-account-inbound-endpoint")

    # Direct navigation to /new patches back with error.
    {:ok, _new_view, html} = live(conn, "#{base_a}/new") |> follow_redirect(conn, base_a)
    assert html =~ "do not have permission"

    {:ok, view, _html} = live(conn, "#{base_a}/#{ep.id}")
    refute has_element?(view, "#account-inbound-edit")
    refute has_element?(view, "#account-inbound-disable")
    refute has_element?(view, "#account-inbound-delete")
    refute has_element?(view, "#account-inbound-reveal")
    refute has_element?(view, "#account-inbound-rotate")

    # Can open event sheet and inspect payload, but Replay button is hidden.
    view |> element("#open-account-inbound-event-#{ev.id}") |> render_click()
    assert has_element?(view, "#account-inbound-event-sheet")
    refute has_element?(view, "#replay-account-inbound-event")

    # Forged events are refused in the context.
    render_click(view, "reveal", %{})
    refute has_element?(view, "#account-inbound-secret-modal")
    refute render(view) =~ ep.secret

    before =
      Repo.aggregate(
        from(r in "runs", prefix: "pgflow", where: r.flow_slug == "webhook_inbound_process"),
        :count
      )

    render_click(view, "replay", %{"id" => ev.id})

    assert Repo.aggregate(
             from(r in "runs", prefix: "pgflow", where: r.flow_slug == "webhook_inbound_process"),
             :count
           ) == before
  end

  test "hides and refuses create, reveal, rotate, and verifier changes while impersonating", %{
    conn: conn,
    account_a: account_a,
    owner_a: owner_a,
    base_a: base_a
  } do
    target =
      member_with_permissions(account_a, ["inbound_webhooks:view", "inbound_webhooks:manage"])

    ep =
      inbound_endpoint_fixture(
        account_id: account_a.id,
        handler: "acct_configurable_page",
        auth_type: :header_secret,
        auth_config: %{"header" => "x-imp-secret"},
        name: "Imp Target"
      )

    conn =
      conn
      |> Map.replace!(:secret_key_base, GoodBaseWeb.Endpoint.config(:secret_key_base))
      |> log_in_user(owner_a)

    token = get_session(conn, :user_token)
    owner_scope = GoodBase.AuthorizationFixtures.account_scope_fixture(owner_a, account_a)

    {:ok, _row} =
      Impersonation.start(owner_scope, target.id,
        session_token_id: Accounts.session_token_id(token)
      )

    {:ok, index_view, _html} = live(conn, base_a)
    refute has_element?(index_view, "#new-account-inbound-endpoint")

    {:ok, view, html} = live(conn, "#{base_a}/#{ep.id}")
    assert html =~ "Hidden while impersonating"
    refute has_element?(view, "#account-inbound-reveal")
    refute has_element?(view, "#account-inbound-rotate")

    # Edit form hides configurable auth fields while impersonating, and saving a
    # rename succeeds without disturbing existing auth_config.
    view |> element("#account-inbound-edit") |> render_click()
    assert has_element?(view, "#account-inbound-edit-modal")
    refute has_element?(view, "#account-inbound-edit-auth-fields")

    view
    |> form("#account-inbound-edit-form",
      endpoint: %{"name" => "Imp Renamed", "description" => "Safe edit"}
    )
    |> render_submit()

    assert render(view) =~ "Imp Renamed"
    reloaded = GoodBase.Repo.get!(GoodBase.Webhooks.Inbound.Endpoint, ep.id)
    assert reloaded.name == "Imp Renamed"
    assert reloaded.auth_type == :header_secret
    assert reloaded.auth_config == %{"header" => "x-imp-secret"}
  end

  test "isolates account B and installation endpoints and shows withdrawn handler state", %{
    conn: conn,
    account_a: account_a,
    account_b: account_b,
    owner_a: owner_a,
    base_a: base_a
  } do
    ep_a =
      inbound_endpoint_fixture(
        account_id: account_a.id,
        handler: "acct_configurable_page",
        auth_type: :bearer,
        name: "Account A Hook"
      )

    ev_a = inbound_event_fixture(ep_a)

    ep_b =
      inbound_endpoint_fixture(
        account_id: account_b.id,
        handler: "example",
        name: "Account B Hook"
      )

    ep_inst = inbound_endpoint_fixture(account_id: nil, handler: "example", name: "Install Hook")

    conn = log_in_user(conn, owner_a)
    {:ok, _index_view, html} = live(conn, base_a)
    assert html =~ "Account A Hook"
    refute html =~ "Account B Hook"
    refute html =~ "Install Hook"

    # Visiting B's or installation's endpoint redirects to A's index.
    assert {:error, {:live_redirect, %{to: ^base_a}}} = live(conn, "#{base_a}/#{ep_b.id}")
    assert {:error, {:live_redirect, %{to: ^base_a}}} = live(conn, "#{base_a}/#{ep_inst.id}")

    # Withdraw account eligibility: badge on index, notice on detail, Replay hidden, still deletable.
    Application.put_env(:goodbase_webhooks, GoodBase.Webhooks.Inbound,
      handlers: [GoodBase.Webhooks.Inbound.Example, WithdrawnPageHandler]
    )

    {:ok, index_after, _} = live(conn, base_a)
    assert has_element?(index_after, "#account-inbound-handler-unavailable-#{ep_a.id}")

    {:ok, detail_after, _} = live(conn, "#{base_a}/#{ep_a.id}")
    assert has_element?(detail_after, "#account-inbound-ineligible-handler-notice")

    detail_after |> element("#open-account-inbound-event-#{ev_a.id}") |> render_click()
    assert has_element?(detail_after, "#account-inbound-event-sheet")
    refute has_element?(detail_after, "#replay-account-inbound-event")

    # Still deletable.
    detail_after |> element("#account-inbound-delete") |> render_click()

    {:ok, _after_del, del_html} =
      detail_after
      |> element("#account-inbound-delete-dialog button[phx-click='delete']")
      |> render_click()
      |> follow_redirect(conn, base_a)

    assert del_html =~ "Endpoint deleted."
    refute Repo.get(Endpoint, ep_a.id)
  end

  test "live permission revocation hides manage controls", %{
    conn: conn,
    account_a: account_a,
    owner_a: owner_a,
    base_a: base_a
  } do
    ep = inbound_endpoint_fixture(account_id: account_a.id, handler: "example")
    owner_scope = GoodBase.AuthorizationFixtures.account_scope_fixture(owner_a, account_a)

    user = user_fixture()
    au = account_user_fixture(user, account_a, nil)

    role =
      GoodBase.AuthorizationFixtures.role_fixture(account_a,
        permissions: ["inbound_webhooks:view", "inbound_webhooks:manage"]
      )

    :ok = GoodBase.AuthorizationFixtures.assign_role(au, role)

    conn = log_in_user(conn, user)
    {:ok, view, _html} = live(conn, "#{base_a}/#{ep.id}")
    assert has_element?(view, "#account-inbound-reveal")
    assert has_element?(view, "#account-inbound-edit")

    # Revoke manage while keeping view.
    {:ok, _} =
      Authorization.update_role(owner_scope, role.id, %{permissions: ["inbound_webhooks:view"]})

    # Wait for PubSub message to be handled.
    _ = :sys.get_state(view.pid)
    refute has_element?(view, "#account-inbound-reveal")
    refute has_element?(view, "#account-inbound-edit")
  end
end
