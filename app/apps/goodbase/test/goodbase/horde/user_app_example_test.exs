defmodule GoodBase.Horde.UserAppExampleTest do
  use ExUnit.Case, async: false

  @moduletag :horde

  alias GoodBase.Horde, as: BaseHorde
  alias UserApp.{Reconciler, SessionWorker}

  defp allow_user_app_modules(modules) do
    original = Application.get_env(:goodbase, BaseHorde)

    Application.put_env(
      :goodbase,
      BaseHorde,
      Keyword.put(original || [], :allowed_modules, modules)
    )

    on_exit(fn ->
      if is_nil(original) do
        Application.delete_env(:goodbase, BaseHorde)
      else
        Application.put_env(:goodbase, BaseHorde, original)
      end
    end)
  end

  describe "UserApp.SessionWorker (keyed worker)" do
    test "starts, stores state, deduplicates by key, and runs terminate/2 on stop" do
      allow_user_app_modules([SessionWorker])
      test_pid = self()
      session_id = "sess-#{System.unique_integer([:positive])}"

      on_terminate = fn reason, data ->
        send(test_pid, {:terminated, reason, data})
      end

      assert {:ok, pid} = SessionWorker.ensure_started(session_id, on_terminate: on_terminate)
      on_exit(fn -> SessionWorker.stop(session_id) end)

      assert SessionWorker.whereis(session_id) == pid
      assert {:ok, ^pid} = SessionWorker.ensure_started(session_id)

      assert :ok = SessionWorker.put_value(session_id, :status, :active)
      assert SessionWorker.get_data(session_id) == %{status: :active}

      ref = Process.monitor(pid)
      assert :ok = SessionWorker.stop(session_id)
      assert_receive {:DOWN, ^ref, :process, ^pid, _reason}
      assert_receive {:terminated, :shutdown, %{status: :active}}
      assert SessionWorker.whereis(session_id) == nil
    end
  end

  describe "UserApp.Reconciler (cluster singleton)" do
    test "runs a single cluster-wide instance and serves calls via its Horde tuple" do
      allow_user_app_modules([Reconciler])
      test_pid = self()

      assert {:ok, pid} = Reconciler.ensure_started(on_run: &send(test_pid, {:ran, &1}))
      on_exit(fn -> BaseHorde.terminate_child(pid) end)

      assert Reconciler.whereis() == pid
      assert {:ok, ^pid} = Reconciler.ensure_started()

      assert Reconciler.run_now() == 1
      assert Reconciler.run_now() == 2
      assert_received {:ran, 1}
      assert_received {:ran, 2}
    end
  end
end
