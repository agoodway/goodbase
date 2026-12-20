defmodule GoodBaseWeb.Admin.ClusterLiveTest do
  use GoodBaseWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias GoodBase.Workloads

  test "ordinary users get a 404", %{conn: conn} do
    %{conn: conn} = register_and_log_in_user(%{conn: conn})
    assert_error_sent 404, fn -> get(conn, ~p"/admin/cluster") end
  end

  describe "superadmin cluster view" do
    setup :register_and_log_in_superadmin

    test "boot selection does not imply a live provider", %{conn: conn} do
      GoodBase.TestEnv.put_env_on_exit(:goodbase, :selected_workloads, MapSet.new([:files]))
      {:ok, view, _} = live(conn, ~p"/admin/cluster")

      assert has_element?(view, "#admin-nav-cluster[aria-current=page]")
      assert has_element?(view, "#cluster-nodes code", "files")
      assert has_element?(view, "#no-providers")
    end

    test "counts the snapshot and subsequent changes per exact workload and node", %{conn: conn} do
      Workloads.register(:files)
      Workloads.register(:files, :uploads)
      {:ok, view, _} = live(conn, ~p"/admin/cluster")
      assert has_element?(view, "#cluster-providers tr", ~r/files:uploads\s+.*\s+1/s)

      other = start_supervised!({Agent, fn -> Workloads.register(:files, :uploads) end})
      assert has_element?(view, "#cluster-providers tr", ~r/files:uploads\s+.*\s+2/s)

      Workloads.unregister(:files, :uploads)
      assert has_element?(view, "#cluster-providers tr", ~r/files:uploads\s+.*\s+1/s)

      Agent.update(other, fn _ -> Workloads.unregister(:files, :uploads) end)
      refute has_element?(view, "#cluster-providers code", "files:uploads")
      assert has_element?(view, "#cluster-providers code", "files")
    end
  end
end
