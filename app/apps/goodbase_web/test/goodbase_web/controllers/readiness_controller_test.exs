defmodule GoodBaseWeb.ReadinessControllerTest do
  use GoodBaseWeb.ConnCase, async: false
  alias GoodBase.{Plugins, Repo}
  alias GoodBase.Plugins.{Catalog, Registration}

  test "a selected required runtime blocks serving before boot, without disclosing its identity" do
    row = %Registration{
      kind: :runtime,
      plugin_id: "probe.media",
      key: "pool",
      capability: nil,
      options: %{scope: :node, workload: :probe, startup: :required}
    }

    catalog = %Catalog{
      order: [row.plugin_id],
      by_id: %{row.plugin_id => %{registrations: [row], contract_id: "v1"}}
    }

    probe = fn selected ->
      Plugins.with_candidate(%{catalog | selected_workloads: MapSet.new(selected)}, fn ->
        get(build_conn(), "/health/ready")
      end)
    end

    blocked = probe.([:probe])
    assert get_resp_header(blocked, "cache-control") == ["no-store"]
    assert json_response(blocked, 503) == %{"status" => "unavailable"}
    assert json_response(probe.([]), 200) == %{"status" => "ready"}
  end

  test "a later expansion is compatible but a missing intermediate requirement blocks service", %{
    conn: conn
  } do
    Repo.query!("INSERT INTO schema_migrations(version) VALUES (99999999999999)")
    assert json_response(get(conn, "/health/ready"), 200) == %{"status" => "ready"}
    Repo.query!("DELETE FROM schema_migrations WHERE version = 20261226090100")
    assert json_response(get(conn, "/health/ready"), 503) == %{"status" => "unavailable"}
  end

  test "production permits the exact probe on HTTP while preserving application redirects" do
    path = Path.expand("../../../../..", __DIR__)
    prod = Config.Reader.read!(Path.join(path, "config/prod.exs"), env: :prod)
    ssl = Plug.SSL.init(prod[:goodbase_web][GoodBaseWeb.Endpoint][:force_ssl])

    check = fn path ->
      Plug.SSL.call(Plug.Test.conn(:get, "http://probe.internal" <> path), ssl)
    end

    refute check.("/health/ready").halted
    assert check.("/health/ready/other").status == 301
    assert check.("/users/log-in").status == 301
  end
end
