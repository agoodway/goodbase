defmodule GoodBaseWeb.Admin.WorkflowsLiveTest do
  use GoodBaseWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  alias GoodBase.Repo

  # `audit_deliver` is a job with one step of the same name, created by its
  # migration, so runs can be inserted against it.
  @slug "audit_deliver"

  defp insert_run(status, opts \\ []) do
    id = Ecto.UUID.generate()
    started_at = Keyword.get(opts, :started_at, DateTime.add(DateTime.utc_now(), -60))
    finished_at = DateTime.add(started_at, 2)

    Repo.insert_all(
      "runs",
      [
        %{
          run_id: Ecto.UUID.dump!(id),
          flow_slug: @slug,
          status: status,
          input: %{"entry" => %{"action" => "thing.done"}},
          started_at: started_at,
          completed_at: if(status == "completed", do: finished_at),
          failed_at: if(status == "failed", do: finished_at)
        }
      ],
      prefix: "pgflow"
    )

    if error = opts[:error] do
      Repo.insert_all(
        "step_states",
        [
          %{
            run_id: Ecto.UUID.dump!(id),
            flow_slug: @slug,
            step_slug: @slug,
            status: "failed",
            initial_tasks: 1,
            remaining_tasks: 1,
            error_message: error,
            created_at: started_at,
            started_at: started_at,
            failed_at: finished_at
          }
        ],
        prefix: "pgflow"
      )
    end

    id
  end

  describe "access" do
    test "signed-out users go to login", %{conn: conn} do
      assert {:error, {:redirect, %{to: "/users/log-in"}}} = live(conn, ~p"/admin/workflows")
      assert {:error, {:redirect, %{to: "/users/log-in"}}} = live(conn, ~p"/admin/workflows/runs")
    end

    test "non-superadmins get a 404", %{conn: conn} do
      %{conn: conn} = register_and_log_in_user(%{conn: conn})
      id = insert_run("completed")

      assert_error_sent 404, fn -> get(conn, ~p"/admin/workflows") end
      assert_error_sent 404, fn -> get(conn, ~p"/admin/workflows/runs") end
      assert_error_sent 404, fn -> get(conn, ~p"/admin/workflows/runs/#{id}") end
    end
  end

  describe "overview" do
    setup :register_and_log_in_superadmin

    test "shows the definitions and links the latest failure", %{conn: conn} do
      insert_run("completed")
      failed = insert_run("failed", error: "boom")

      {:ok, view, _html} = live(conn, ~p"/admin/workflows")

      assert has_element?(view, ~s|#admin-nav-workflows[aria-current="page"]|)
      assert has_element?(view, "#definition-#{@slug}", "1 failed")
      assert has_element?(view, ~s|#failure-#{failed} a[href="/admin/workflows/runs/#{failed}"]|)
      # PgFlow does not start in test, so no worker has registered.
      assert has_element?(view, "#workflows-workers", "No workers have registered")
    end
  end

  describe "runs" do
    setup :register_and_log_in_superadmin

    test "filters by status from the URL", %{conn: conn} do
      completed = insert_run("completed")
      failed = insert_run("failed")

      {:ok, view, _html} = live(conn, ~p"/admin/workflows/runs")
      assert has_element?(view, "#run-#{completed}")
      assert has_element?(view, "#run-#{failed}")

      {:ok, view, _html} = live(conn, ~p"/admin/workflows/runs?status=eq.failed")
      refute has_element?(view, "#run-#{completed}")
      assert has_element?(view, "#run-#{failed}", "failed")
    end

    test "ignores a flow that is not a definition", %{conn: conn} do
      run = insert_run("completed")

      {:ok, view, _html} = live(conn, ~p"/admin/workflows/runs?flow=eq.nope")
      assert has_element?(view, "#run-#{run}")
    end
  end

  describe "run" do
    setup :register_and_log_in_superadmin

    test "shows a failed step's error and the input", %{conn: conn} do
      id = insert_run("failed", error: "GoodAudit answered 500")

      {:ok, view, _html} = live(conn, ~p"/admin/workflows/runs/#{id}")

      assert has_element?(view, "#step-#{@slug} [data-role=step-error]", "GoodAudit answered 500")
      assert has_element?(view, "#workflow-run-input", "thing.done")
      refute has_element?(view, "#workflow-run-output")
    end

    test "an unknown or malformed id answers 404", %{conn: conn} do
      assert_error_sent 404, fn ->
        get(conn, ~p"/admin/workflows/runs/#{Ecto.UUID.generate()}")
      end

      assert_error_sent 404, fn -> get(conn, ~p"/admin/workflows/runs/not-a-uuid") end
    end
  end
end
