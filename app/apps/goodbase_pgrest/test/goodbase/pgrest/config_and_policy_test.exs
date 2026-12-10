defmodule GoodBase.PgRest.ConfigAndPolicyTest do
  use GoodBase.PgRest.Case

  alias GoodBase.Authorization.Rule
  alias GoodBase.PgRest.{Authorization, Config, Metrics, Policy, Supervisor}
  alias GoodBase.PgRest.DebugLog.Handler, as: DebugLogHandler
  alias GoodBase.PgRest.{TestEchoFunction, TestProject}
  alias GoodBase.PgRestWeb.Plug, as: PgRestWebPlug

  describe "default-off lifecycle" do
    test "defaults to disabled with no cached runtime and empty supervisor" do
      refute GoodBase.PgRest.enabled?()
      assert Config.runtime() == nil

      sup_name = :"pgrest_test_sup_#{System.unique_integer([:positive])}"
      pid = start_supervised!({Supervisor, name: sup_name})
      assert Elixir.Supervisor.which_children(pid) == []
    end

    test "GoodBase.PgRestWeb.Plug passes through untouched when disabled" do
      conn =
        build_conn(:get, "/rest/v1/gb_rest_test_projects")
        |> PgRestWebPlug.call([])

      refute conn.halted
      assert conn.status == nil
      assert conn.path_info == ["rest", "v1", "gb_rest_test_projects"]
    end

    test "stopping RuntimeGuard clears cached runtime from :persistent_term" do
      Application.put_env(:goodbase_pgrest, :enabled, true)
      Application.put_env(:goodbase_pgrest, :modules, [TestProject])
      reg_name = :"pgrest_guard_reg_#{System.unique_integer([:positive])}"
      sup_name = :"pgrest_guard_sup_#{System.unique_integer([:positive])}"
      Application.put_env(:goodbase_pgrest, :registry, reg_name)

      pid = start_supervised!({Supervisor, name: sup_name})
      assert Config.runtime() != nil

      # Crashing RuntimeGuard clears then immediately repopulates :persistent_term on restart.
      [{_, guard_pid, _, _}] =
        Enum.filter(Elixir.Supervisor.which_children(pid), fn {id, _, _, _} ->
          id == GoodBase.PgRest.RuntimeGuard
        end)

      guard_ref = Process.monitor(guard_pid)
      Process.exit(guard_pid, :kill)
      assert_receive {:DOWN, ^guard_ref, :process, ^guard_pid, :killed}

      # Wait for the supervisor to restart RuntimeGuard.
      _ = Elixir.Supervisor.which_children(pid)
      assert Config.runtime() != nil

      ref = Process.monitor(pid)
      :ok = stop_supervised(Supervisor)
      assert_receive {:DOWN, ^ref, :process, ^pid, _reason}
      assert Config.runtime() == nil
    end
  end

  describe "Config.validate!/0 and registry_opts/0" do
    test "rejects unknown top-level keys" do
      Application.put_env(:goodbase_pgrest, :modules, [TestProject])
      Application.put_env(:goodbase_pgrest, :bogus_option, true)

      assert_raise ArgumentError, ~r/unknown :goodbase_pgrest config option/, fn ->
        Config.validate!()
      end
    end

    test "rejects invalid PgRest.Plug options during Config.validate!/0" do
      Application.put_env(:goodbase_pgrest, :modules, [TestProject])
      Application.put_env(:goodbase_pgrest, :statement_timeout, "not-a-pg-interval")

      assert_raise ArgumentError, ~r/invalid PgRest\.Plug option :statement_timeout/, fn ->
        Config.validate!()
      end
    end

    test "rejects root mount path" do
      Application.put_env(:goodbase_pgrest, :modules, [TestProject])
      Application.put_env(:goodbase_pgrest, :mount_path, "/")

      assert_raise ArgumentError, ~r/:mount_path must have at least one path segment/, fn ->
        Config.validate!()
      end
    end

    test "rejects missing :otp_app and :modules" do
      assert_raise ArgumentError, ~r/requires :otp_app or :modules/, fn ->
        Config.validate!()
      end
    end

    test "rejects auth: :rls without :rls options" do
      Application.put_env(:goodbase_pgrest, :modules, [TestProject])
      Application.put_env(:goodbase_pgrest, :auth, :rls)

      assert_raise ArgumentError, ~r/requires a non-empty :rls option list/, fn ->
        Config.validate!()
      end
    end

    test "introspect defaults :repo and :authorization and rejects mismatched :authorization" do
      Application.put_env(:goodbase_pgrest, :modules, [TestProject])
      Application.put_env(:goodbase_pgrest, :introspect, only: ["gb_rest_test_introspected"])

      opts = Config.registry_opts()
      introspect = Keyword.fetch!(opts, :introspect)
      assert introspect[:repo] == GoodBase.Repo
      assert introspect[:authorization] == Authorization
      assert introspect[:mode] == :app

      Application.put_env(:goodbase_pgrest, :introspect,
        only: ["gb_rest_test_introspected"],
        authorization: SomeOtherAuth
      )

      assert_raise ArgumentError, ~r/must match plug authorization/, fn ->
        Config.validate!()
      end
    end

    test "loads :otp_app when configured" do
      Application.put_env(:goodbase_pgrest, :otp_app, :goodbase_pgrest)
      assert :ok == Config.validate!()
    end
  end

  describe "Policy.validate/1" do
    test "passes for known permissions on resources, functions, and function_permissions" do
      assert :ok ==
               Policy.validate(
                 resources: [TestProject],
                 functions: [TestEchoFunction],
                 function_permissions: %{
                   {"public", "gb_rest_test_introspected"} =>
                     Rule.new("api", :read, "pgrest_test:view")
                 }
               )
    end

    test "rejects unknown permission in function_permissions" do
      assert {:error, msg} =
               Policy.validate(
                 resources: [],
                 functions: [],
                 function_permissions: %{
                   {"public", "secret_fn"} => Rule.new("api", :read, "nonexistent:perm")
                 }
               )

      assert msg =~ "nonexistent:perm"
    end

    test "rejects unknown permission on a resource module" do
      defmodule UnknownPermResource do
        use Ecto.Schema

        use GoodBase.PgRest.Resource,
          account_scoped: false,
          permissions: [read: "unknown_feature:view"]

        schema "gb_rest_test_public_items" do
          field :label, :string
        end
      end

      assert {:error, msg} = Policy.validate(resources: [UnknownPermResource])
      assert msg =~ "unknown_feature:view"
    end
  end

  describe "observability" do
    test "DebugLog.Handler projects table and RPC request stops with account_id and status level" do
      account_id = Ecto.UUID.generate()
      Logger.metadata(pgrest_account_id: account_id)

      on_exit(fn -> Logger.metadata(pgrest_account_id: nil) end)

      assert {:ok, ok_entry} =
               DebugLogHandler.project(
                 [:pgrest, :request, :stop],
                 %{duration: System.convert_time_unit(12, :millisecond, :native)},
                 %{method: "GET", resource: "tasks", function: nil, status: 200, error_code: nil}
               )

      assert ok_entry.level == :info
      assert ok_entry.account_id == account_id
      assert ok_entry.data["resource"] == "tasks"
      assert ok_entry.data["status"] == 200
      assert ok_entry.data["duration_ms"] == 12.0

      assert {:ok, rpc_warn} =
               DebugLogHandler.project(
                 [:pgrest, :request, :stop],
                 %{duration: 0},
                 %{
                   method: "POST",
                   resource: "rpc",
                   function: "gb_rest_test_echo",
                   status: 403,
                   error_code: "42501"
                 }
               )

      assert rpc_warn.level == :warning
      assert rpc_warn.data["function"] == "gb_rest_test_echo"
      assert rpc_warn.data["error_code"] == "42501"

      assert :ignore ==
               DebugLogHandler.project(
                 [:pgrest, :query, :stop],
                 %{duration: 0},
                 %{error_kind: nil, params_count: 1, prepared: true}
               )

      assert {:ok, query_err} =
               DebugLogHandler.project(
                 [:pgrest, :query, :stop],
                 %{duration: 0},
                 %{error_kind: :database, params_count: 3, prepared: true}
               )

      assert query_err.level == :error
      assert query_err.account_id == account_id
      assert query_err.data["error_kind"] == "database"
      assert query_err.data["params_count"] == 3

      assert {:ok, exc_entry} =
               DebugLogHandler.project(
                 [:pgrest, :query, :exception],
                 %{duration: 0},
                 %{kind: :exit, params_count: 2, prepared: false}
               )

      assert exc_entry.level == :error
      assert exc_entry.account_id == account_id
      assert exc_entry.data["error_kind"] == "exit"
      assert exc_entry.data["params_count"] == 2
    end

    test "Metrics.metrics/0 exports Telemetry.Metrics definitions" do
      metrics = Metrics.metrics()
      assert length(metrics) == 5
      assert Enum.all?(metrics, &is_struct/1)
    end
  end
end
