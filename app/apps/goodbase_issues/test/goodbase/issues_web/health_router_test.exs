defmodule GoodBase.IssuesWeb.HealthRouterTest do
  use GoodBaseWeb.ConnCase, async: false

  import GoodBase.AccountsFixtures

  alias GoodBase.IssuesWeb.HealthRouter
  alias GoodBase.IssuesWeb.Plugs.HealthForward
  alias GoodBase.Settings
  alias GoodBase.Settings.Cache

  setup do
    original = Application.get_all_env(:goodbase_issues)

    on_exit(fn ->
      for {key, _val} <- Application.get_all_env(:goodbase_issues) do
        Application.delete_env(:goodbase_issues, key)
      end

      for {key, val} <- original do
        Application.put_env(:goodbase_issues, key, val)
      end

      GoodBase.Issues.Supervisor.sync()
    end)

    :ok
  end

  test "returns 200 when local storage is enabled even without cloud credentials" do
    Application.put_env(:goodbase_issues, :local_enabled, true)
    Application.put_env(:goodbase_issues, :cloud_enabled, false)

    resp = HealthRouter.call(build_conn(:get, "/health"), HealthRouter.init([]))
    assert resp.status == 200

    assert Jason.decode!(resp.resp_body) == %{
             "status" => "ok",
             "details" => %{
               "local_enabled" => true,
               "cloud_enabled" => false,
               "cloud_configured" => false
             }
           }
  end

  test "returns 200 when local storage is disabled but cloud forwarding is configured" do
    Application.put_env(:goodbase_issues, :local_enabled, false)
    Application.put_env(:goodbase_issues, :cloud_enabled, true)
    Application.put_env(:goodbase_issues, :api_url, "https://goodissues.test")
    Application.put_env(:goodbase_issues, :api_key, "sk_test_123")
    Application.put_env(:goodbase_issues, :project_id, "proj-1")

    resp = HealthRouter.call(build_conn(:get, "/health"), HealthRouter.init([]))
    assert resp.status == 200
    assert Jason.decode!(resp.resp_body)["details"]["cloud_configured"] == true
  end

  test "returns 503 when neither local storage nor cloud forwarding is active" do
    Application.put_env(:goodbase_issues, :local_enabled, false)
    Application.put_env(:goodbase_issues, :cloud_enabled, true)
    Application.delete_env(:goodbase_issues, :api_url)
    Application.delete_env(:goodbase_issues, :api_key)
    Application.delete_env(:goodbase_issues, :project_id)

    resp = HealthRouter.call(build_conn(:get, "/health"), HealthRouter.init([]))
    assert resp.status == 503
    assert Jason.decode!(resp.resp_body)["status"] == "error"
  end

  test "reflects GoodBase.Settings override for issues:cloud_enabled" do
    scope = user_scope_fixture()

    Application.put_env(:goodbase_issues, :local_enabled, false)
    Application.put_env(:goodbase_issues, :cloud_enabled, true)
    Application.put_env(:goodbase_issues, :api_url, "https://goodissues.test")
    Application.put_env(:goodbase_issues, :api_key, "sk_test_123")
    Application.put_env(:goodbase_issues, :project_id, "proj-1")

    on_exit(fn ->
      Cache.delete("issues:cloud_enabled")
      GoodBase.Issues.Supervisor.sync()
    end)

    assert :ok = Settings.put("issues:cloud_enabled", false, scope)

    resp = HealthRouter.call(build_conn(:get, "/health"), HealthRouter.init([]))
    assert resp.status == 503

    assert Jason.decode!(resp.resp_body) == %{
             "status" => "error",
             "details" => %{
               "local_enabled" => false,
               "cloud_enabled" => false,
               "cloud_configured" => false
             }
           }
  end

  test "returns 404 on unknown subpaths and HealthForward forwards /gi/health only" do
    not_found = HealthRouter.call(build_conn(:get, "/other"), HealthRouter.init([]))
    assert not_found.status == 404

    Application.put_env(:goodbase_issues, :local_enabled, true)

    forwarded =
      build_conn(:get, "/gi/health")
      |> HealthForward.call(HealthForward.init([]))

    assert forwarded.halted
    assert forwarded.status == 200

    passthrough =
      build_conn(:get, "/gi/other")
      |> HealthForward.call(HealthForward.init([]))

    refute passthrough.halted
  end
end
