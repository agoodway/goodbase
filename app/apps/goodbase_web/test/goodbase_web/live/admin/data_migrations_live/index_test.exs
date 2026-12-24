defmodule GoodBaseWeb.Admin.DataMigrationsLive.IndexTest do
  use GoodBaseWeb.ConnCase, async: false
  import Phoenix.LiveViewTest
  import GoodBase.AccountsFixtures
  alias GoodBase.DataMigration.{Approval, Definition, Operations, PluginSource, Store}
  alias GoodBase.Plugins.Deployment
  alias GoodBase.{Repo, TestEnv}
  alias GoodBaseWeb.UserAuth

  @path "/admin/data-migrations"

  defmodule Manual do
    use GoodBase.DataMigration, owner: "sample", version: 1, trigger: :manual

    def approval_inputs(_),
      do:
        {:ok,
         %{
           financial: true,
           summary: "Two categories",
           input_digest: Definition.digest(1),
           fence_revision: 2,
           journal_watermark: "private-watermark"
         }}

    def approval_granted(_, _), do: :ok
    def approval_revoked(_, _), do: :ok
    @impl true
    def run_batch(_, _, _), do: {:done, 0}
  end

  defmodule Cleanup do
    use GoodBase.DataMigration, owner: "sample", version: 2, phase: :cleanup
    @impl true
    def run_batch(_, _, _), do: {:done, 0}
  end

  defp run_fixture(version \\ 1) do
    TestEnv.put_env_on_exit(:goodbase, :extra_data_migrations,
      manual: {"sample", Manual},
      cleanup: {"sample", Cleanup}
    )

    plan = PluginSource.build!(Deployment.catalog!())

    intent = %{
      environment: "test",
      generation: 1,
      deployment_id: "release-one",
      digest: "sha256:" <> plan.digest,
      plugin_fingerprint: plan.digest,
      build_id: "one",
      plan_digest: plan.digest
    }

    {:ok, _} = Store.begin_deploy(intent)
    definition = Enum.find(plan.definitions, &(&1.owner == "sample" and &1.version == version))
    {:ok, run} = Store.ensure_run(definition, intent)
    run
  end

  setup %{conn: conn} do
    admin = superadmin_fixture()
    %{admin: admin, signed: log_in_user(conn, admin)}
  end

  test "only admins see the empty dashboard", %{conn: conn, signed: signed} do
    assert_error_sent 404, fn -> get(log_in_user(conn, user_fixture()), @path) end
    {:ok, view, _} = live(signed, @path)
    assert has_element?(view, "#no-runs", "No data migrations")
  end

  test "logout disconnects the browser session and prevents a late command", %{
    conn: conn,
    admin: admin
  } do
    r = run_fixture()
    login = UserAuth.log_in_user(init_test_session(conn, %{}), admin)
    topic = get_session(login, :live_socket_id)
    GoodBaseWeb.Endpoint.subscribe(topic)
    page = get(init_test_session(conn, get_session(login)), @path <> "?run=#{r.id}")
    {:ok, view, _} = live(page)
    delete(init_test_session(conn, get_session(login)), "/users/log-out")
    assert_receive %Phoenix.Socket.Broadcast{topic: ^topic, event: "disconnect"}
    assert {:error, {:redirect, _}} = click(view, "#pause")
    assert run_status(admin, r) == :pending
  end

  for action <- [:demote, :delete] do
    test "#{action} prevents commands on an open view", %{signed: signed, admin: admin} do
      r = run_fixture()
      {:ok, view, _} = live(signed, @path <> "?run=#{r.id}")

      case unquote(action) do
        :demote -> Repo.update!(Ecto.Changeset.change(admin, superadmin: false))
        :delete -> Repo.delete!(admin)
      end

      assert {:error, {:redirect, _}} = click(view, "#pause")
      assert run_status(superadmin_fixture(), r) == :pending
    end
  end

  test "keyboard link opens redacted failure history with unknown total and retry", %{
    signed: signed,
    admin: admin
  } do
    r = run_fixture()
    {:ok, claim} = Store.claim(r.id, :job)
    {:ok, _} = Store.checkpoint(claim, {:continue, "private-cursor", 1})
    {:ok, claim} = Store.claim(r.id, :job)
    {:ok, _} = Store.checkpoint(claim, {:error, :private_error})
    {:ok, view, html} = live(signed, @path)
    assert html =~ "release-one"
    assert html =~ "1 processed"
    click(view, ~s(a[href*="#{r.id}"][aria-label]))
    assert has_element?(view, "#history", "Failed")
    assert has_element?(view, "#run-title[tabindex='-1'][phx-mounted]", "sample")
    assert has_element?(view, "button#retry")
    assert render(view) =~ "Two categories"
    refute render(view) =~ "private"
    click(view, "#retry")
    assert has_element?(view, "#flash-info", "Retry queued.")
    assert run_status(admin, r) == :pending
    view |> element("a", "All runs") |> render_click()
    assert has_element?(view, "#runs-heading[tabindex='-1'][phx-mounted]")
    assert has_element?(view, "#runs", "Pending")
  end

  test "stale commands refresh the reviewed revision", %{signed: signed, admin: admin} do
    r = run_fixture()
    {:ok, view, _} = live(signed, @path <> "?run=#{r.id}")
    {:ok, _} = Operations.command(user_scope_fixture(admin), r.id, r.revision, :pause)
    click(view, "#pause")
    assert has_element?(view, "#flash-error", "changed")
    click(view, "#resume")
    assert run_status(admin, r) == :pending
  end

  test "financial approval and revocation use the server review", %{signed: signed} do
    r = run_fixture()
    {:ok, view, _} = live(signed, @path <> "?run=#{r.id}")
    click(view, "#approve")
    assert Approval.latest(r.id).journal_watermark == "private-watermark"
    click(view, "#revoke")
    assert Approval.latest(r.id).revoked_at
  end

  test "cleanup requires separate confirmation", %{signed: signed} do
    r = run_fixture(2)
    {:ok, view, _} = live(signed, @path <> "?run=#{r.id}")
    click(view, "#approve")
    click(view, "#approve")
    refute Approval.latest(r.id)
    click(view, "#cleanup-confirm")
    assert has_element?(view, "#flash-info", "Cleanup approved.")
    assert Approval.latest(r.id).action == "cleanup"
  end

  test "the refreshed list shows a known total and confirmed delivery pauses for review", %{
    signed: signed,
    admin: admin
  } do
    r = run_fixture()
    {:ok, view, _} = live(signed, @path)
    Repo.update!(Ecto.Changeset.change(r, total: 10))
    {:ok, claim} = Store.claim(r.id, :job)
    {:ok, effect} = Store.prepare_effect(claim, "private-provider")
    {:ok, _} = Store.mark_sending(claim, effect.id)
    {:ok, _} = Store.park_effect(claim, effect.id, :private)
    click(view, "button[phx-click=refresh]")
    assert has_element?(view, "#runs", "0 of 10 processed")
    click(view, ~s(a[href*="#{r.id}"][aria-label]))
    submit(view, "#resolve", %{result: "confirmed", evidence: "incident-1"})
    assert run_status(admin, r) == :paused
    refute has_element?(view, "#effect")
  end

  test "external resolution and retirement require evidence", %{signed: signed, admin: admin} do
    r = run_fixture()
    {:ok, claim} = Store.claim(r.id, :job)
    {:ok, effect} = Store.prepare_effect(claim, "private-provider")
    {:ok, _} = Store.mark_sending(claim, effect.id)
    {:ok, _} = Store.park_effect(claim, effect.id, :private)
    {:ok, view, html} = live(signed, @path <> "?run=#{r.id}")
    refute html =~ "private"
    assert has_element?(view, "#resolve input[required]")
    submit(view, "#resolve", %{result: "not_sent", evidence: " "})
    assert has_element?(view, "#flash-error", "evidence")
    assert run_status(admin, r) == :needs_review
    submit(view, "#resolve", %{result: "not_sent", evidence: "private-ticket"})
    assert has_element?(view, "#effect", "Prepared")
    submit(view, "#retire", %{evidence: "private-ticket"})
    assert run_status(admin, r) == :retired
    refute render(view) =~ "private"
  end

  defp run_status(admin, run) do
    {:ok, detail} = Operations.get(user_scope_fixture(admin), run.id)
    detail.status
  end

  defp click(view, selector), do: view |> element(selector) |> render_click()
  defp submit(view, selector, attrs), do: view |> form(selector, attrs) |> render_submit()
end
