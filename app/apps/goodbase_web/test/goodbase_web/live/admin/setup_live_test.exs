defmodule GoodBaseWeb.Admin.SetupLiveTest do
  # Not async: the tests change the :setup_providers application env.
  use GoodBaseWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias GoodBase.Repo
  alias GoodBase.Setup
  alias GoodBase.Setup.{Result, Step}

  defmodule Fake do
    @behaviour GoodBase.Setup.Provider
    def label, do: "Fake provider"
    def steps(opts), do: Application.fetch_env!(:goodbase, :setup_live_test_fake).(opts)

    def run(_scope, "failure", _params), do: {:error, "private response body"}

    def run(_scope, "endpoint", _params) do
      Application.put_env(:goodbase, :setup_live_test_endpoint_done, true)
      :ok
    end
  end

  setup :register_and_log_in_superadmin

  setup do
    previous = Application.get_env(:goodbase, :setup_providers)
    previous_opts = Application.get_env(:goodbase, Setup)
    Application.put_env(:goodbase, :setup_providers, fake: Fake)

    on_exit(fn ->
      restore(:setup_providers, previous)
      restore(Setup, previous_opts)
      Application.delete_env(:goodbase, :setup_live_test_fake)
      Application.delete_env(:goodbase, :setup_live_test_endpoint_done)
    end)
  end

  defp restore(key, nil), do: Application.delete_env(:goodbase, key)
  defp restore(key, value), do: Application.put_env(:goodbase, key, value)

  defp fake(fun), do: Application.put_env(:goodbase, :setup_live_test_fake, fun)

  defp checklist do
    fake(fn _opts ->
      endpoint_done = Application.get_env(:goodbase, :setup_live_test_endpoint_done, false)

      [
        %Step{id: "key", label: "API key", status: :done},
        %Step{
          id: "endpoint",
          label: "Webhook endpoint",
          status: if(endpoint_done, do: :done, else: :todo),
          action: :auto
        },
        %Step{
          id: "permission",
          label: "Key permission",
          status: :blocked,
          detail: "Set FAKE_SECRET_KEY on the host"
        }
      ]
    end)
  end

  defp save_result(step_id, status, checked_at) do
    Repo.insert!(%Result{
      provider: "fake",
      step_id: step_id,
      label: step_id,
      position: 0,
      status: status,
      required: true,
      checked_at: checked_at
    })
  end

  test "shows an empty state and no banner without providers", %{conn: conn} do
    Application.put_env(:goodbase, :setup_providers, [])

    {:ok, view, _html} = live(conn, ~p"/admin/setup")

    assert has_element?(view, "#setup-empty", "Nothing to set up")
    refute has_element?(view, "#admin-setup-banner")

    {:ok, other, _html} = live(conn, ~p"/admin/settings")
    refute has_element?(other, "#admin-setup-banner")
  end

  test "lists each step with its status, Fix it for an :auto step and the blocked instruction",
       %{conn: conn} do
    checklist()

    {:ok, view, _html} = live(conn, ~p"/admin/setup")

    assert has_element?(view, "#setup-fake", "Fake provider")
    assert has_element?(view, "#setup-fake-key .status-badge", "Done")
    refute has_element?(view, "#setup-run-fake-key")

    assert has_element?(view, "#setup-fake-endpoint .status-badge", "To do")
    assert has_element?(view, "#setup-run-fake-endpoint", "Fix it")

    assert has_element?(view, "#setup-fake-permission .status-badge", "Blocked")
    assert has_element?(view, "#setup-fake-permission", "Set FAKE_SECRET_KEY on the host")
    refute has_element?(view, "#setup-run-fake-permission")

    assert has_element?(view, "#setup-interval", "Background check every 15 minutes.")
    refute has_element?(view, "#setup-checked-at", "never")
  end

  test "Fix it keeps raw provider errors out of the flash", %{conn: conn} do
    fake(fn _ -> [%Step{id: "failure", label: "Failing step", status: :todo, action: :auto}] end)
    {:ok, view, _html} = live(conn, ~p"/admin/setup")
    view |> element("#setup-run-fake-failure") |> render_click()
    assert has_element?(view, "#flash-error", "Fix it failed")
    refute has_element?(view, "#flash-error", "private response body")
  end

  test "Fix it runs the step and the reloaded row shows done", %{conn: conn} do
    checklist()

    {:ok, view, _html} = live(conn, ~p"/admin/setup")

    view |> element("#setup-run-fake-endpoint") |> render_click()

    assert has_element?(view, "#setup-fake-endpoint .status-badge", "Done")
    refute has_element?(view, "#setup-run-fake-endpoint")
    assert Repo.get_by!(Result, provider: "fake", step_id: "endpoint").status == :done
  end

  test "the banner on another admin page appears while steps are pending and goes once done",
       %{conn: conn} do
    checklist()

    {:ok, view, _html} = live(conn, ~p"/admin/settings")

    assert has_element?(
             view,
             "#admin-setup-banner a[href='/admin/setup']",
             "2 setup steps need attention"
           )

    # The banner stays off the setup page, which lists the steps itself.
    {:ok, setup, _html} = live(conn, ~p"/admin/setup")
    refute has_element?(setup, "#admin-setup-banner")

    setup |> element("#setup-run-fake-endpoint") |> render_click()
    fake(fn _opts -> [%Step{id: "key", label: "API key", status: :done}] end)

    {:ok, view, _html} = live(conn, ~p"/admin/settings")
    refute has_element?(view, "#admin-setup-banner")
  end

  test "the banner counts a remote step from its saved :todo result only", %{conn: conn} do
    fake(fn opts ->
      status = if opts[:remote], do: :todo, else: :unknown
      [%Step{id: "remote", label: "Remote", status: status}]
    end)

    {:ok, view, _html} = live(conn, ~p"/admin/settings")
    refute has_element?(view, "#admin-setup-banner")

    save_result("remote", :todo, DateTime.utc_now())

    {:ok, view, _html} = live(conn, ~p"/admin/settings")
    assert has_element?(view, "#admin-setup-banner", "1 setup step needs attention")
  end

  describe "background check warning" do
    setup do
      fake(fn _opts -> [%Step{id: "key", label: "API key", status: :done}] end)
      :ok
    end

    test "warns when the last saved run is older than three intervals", %{conn: conn} do
      save_result("key", :done, DateTime.add(DateTime.utc_now(), -46, :minute))

      {:ok, view, _html} = live(conn, ~p"/admin/setup")

      assert has_element?(view, "#setup-stale", "The background check isn't running")
    end

    test "does not warn about a recent run", %{conn: conn} do
      save_result("key", :done, DateTime.add(DateTime.utc_now(), -30, :minute))

      {:ok, view, _html} = live(conn, ~p"/admin/setup")

      refute has_element?(view, "#setup-stale")
    end

    test "does not warn when the interval is 0", %{conn: conn} do
      Application.put_env(:goodbase, Setup, recheck_interval_minutes: 0)
      save_result("key", :done, DateTime.add(DateTime.utc_now(), -600, :minute))

      {:ok, view, _html} = live(conn, ~p"/admin/setup")

      assert has_element?(view, "#setup-interval", "Background check off.")
      refute has_element?(view, "#setup-stale")
    end

    test "says every minute for an interval of 1", %{conn: conn} do
      Application.put_env(:goodbase, Setup, recheck_interval_minutes: 1)

      {:ok, view, _html} = live(conn, ~p"/admin/setup")

      assert view |> element("#setup-interval") |> render() =~ "Background check every minute."
      refute has_element?(view, "#setup-interval", "minutes")
    end
  end
end
