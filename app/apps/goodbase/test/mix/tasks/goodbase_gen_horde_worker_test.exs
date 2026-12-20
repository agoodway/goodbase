defmodule Mix.Tasks.Goodbase.Gen.HordeWorkerTest do
  use ExUnit.Case, async: false

  @moduletag :horde

  alias GoodBase.Durex.Store, as: DurexStore
  alias Mix.Tasks.Goodbase.Gen.HordeWorker

  setup do
    original_shell = Mix.shell()
    Mix.shell(Mix.Shell.Process)

    tmp_dir =
      Path.join(
        System.tmp_dir!(),
        "goodbase_horde_gen_#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(Path.join(tmp_dir, "apps/my_app"))

    on_exit(fn ->
      Mix.shell(original_shell)
      File.rm_rf!(tmp_dir)
    end)

    {:ok, tmp_dir: tmp_dir}
  end

  defp compile_and_cleanup!(file) do
    compiled = Code.compile_file(file)

    on_exit(fn ->
      Enum.each(compiled, fn {mod, _bytecode} ->
        :code.purge(mod)
        :code.delete(mod)
      end)
    end)

    compiled
  end

  describe "keyed worker generation" do
    test "generates a compilable keyed worker and test in the user app", %{tmp_dir: tmp_dir} do
      unique = System.unique_integer([:positive])
      mod_name = "GenUserApp#{unique}.SessionWorker"
      rel_path = Macro.underscore(mod_name)

      File.cd!(tmp_dir, fn ->
        assert :ok = HordeWorker.run([mod_name, "--app", "my_app"])
      end)

      worker_path = Path.join([tmp_dir, "apps/my_app/lib", "#{rel_path}.ex"])
      test_path = Path.join([tmp_dir, "apps/my_app/test", "#{rel_path}_test.exs"])

      assert File.exists?(worker_path)
      assert File.exists?(test_path)

      assert File.read!(worker_path) =~ "GoodBase.Horde.via({:session_worker, id})"
      assert File.read!(test_path) =~ "defmodule #{mod_name}Test"
      Code.string_to_quoted!(File.read!(test_path))

      [{mod, _}] = compile_and_cleanup!(worker_path)
      id = "key-#{unique}"

      assert {:ok, pid} = mod.ensure_started(id)
      on_exit(fn -> GoodBase.Horde.terminate_child(pid) end)

      assert mod.whereis(id) == pid
      assert {:ok, ^pid} = mod.ensure_started(id)

      ref = Process.monitor(pid)
      assert :ok = mod.stop(id)
      assert_receive {:DOWN, ^ref, :process, ^pid, _reason}

      assert_received {:mix_shell, :info, ["\nNext steps:" <> _ = next_steps]}
      assert next_steps =~ "allowed_modules: [#{mod_name}]"
    end
  end

  describe "singleton generation" do
    test "generates a compilable cluster singleton with custom --key", %{tmp_dir: tmp_dir} do
      unique = System.unique_integer([:positive])
      mod_name = "GenUserApp#{unique}.Reconciler"
      key = "custom_reconciler_#{unique}"
      rel_path = Macro.underscore(mod_name)

      File.cd!(tmp_dir, fn ->
        assert :ok =
                 HordeWorker.run([mod_name, "--app", "my_app", "--singleton", "--key", key])
      end)

      worker_path = Path.join([tmp_dir, "apps/my_app/lib", "#{rel_path}.ex"])
      test_path = Path.join([tmp_dir, "apps/my_app/test", "#{rel_path}_test.exs"])

      assert File.exists?(worker_path)
      assert File.exists?(test_path)
      assert File.read!(worker_path) =~ "@key :#{key}"
      assert File.read!(worker_path) =~ "restart: :permanent"
      Code.string_to_quoted!(File.read!(test_path))

      [{mod, _}] = compile_and_cleanup!(worker_path)

      assert {:ok, pid} = mod.ensure_started()
      on_exit(fn -> GoodBase.Horde.terminate_child(pid) end)

      assert mod.whereis() == pid
      assert {:ok, ^pid} = mod.ensure_started()

      assert_received {:mix_shell, :info, ["2. Bootstrap" <> _ = bootstrap_steps]}
      assert bootstrap_steps =~ "#{mod_name}.ensure_started()"
    end

    test "supports --force to overwrite an existing generated file", %{tmp_dir: tmp_dir} do
      unique = System.unique_integer([:positive])
      mod_name = "GenUserApp#{unique}.OverwriteWorker"
      rel_path = Macro.underscore(mod_name)
      worker_path = Path.join([tmp_dir, "apps/my_app/lib", "#{rel_path}.ex"])

      File.cd!(tmp_dir, fn ->
        assert :ok = HordeWorker.run([mod_name, "--app", "my_app"])
        File.write!(worker_path, "# stale")
        assert :ok = HordeWorker.run([mod_name, "--app", "my_app", "--force"])
      end)

      assert File.read!(worker_path) =~ "defmodule #{mod_name}"
    end
  end

  describe "--durex option" do
    setup tags do
      GoodBase.DataCase.setup_sandbox(tags)
      :ok
    end

    test "generates a compilable Durex-backed keyed worker and DataCase test", %{tmp_dir: tmp_dir} do
      unique = System.unique_integer([:positive])
      mod_name = "GenUserApp#{unique}.DurableSessionWorker"
      rel_path = Macro.underscore(mod_name)

      File.cd!(tmp_dir, fn ->
        assert :ok = HordeWorker.run([mod_name, "--app", "my_app", "--durex"])
      end)

      worker_path = Path.join([tmp_dir, "apps/my_app/lib", "#{rel_path}.ex"])
      test_path = Path.join([tmp_dir, "apps/my_app/test", "#{rel_path}_test.exs"])

      worker_src = File.read!(worker_path)
      test_src = File.read!(test_path)

      assert worker_src =~ "use Durex"
      assert worker_src =~ "store: GoodBase.Durex.Store"
      assert worker_src =~ "Durex.start_sync(__MODULE__"
      assert worker_src =~ "Durex.maybe_restore(__MODULE__"
      assert worker_src =~ "Durex.checkpoint(__MODULE__, state)"
      assert test_src =~ "use GoodBase.DataCase, async: false"
      Code.string_to_quoted!(test_src)

      [{mod, _}] = compile_and_cleanup!(worker_path)
      id = "durable-#{unique}"

      assert {:ok, pid} = mod.ensure_started(id)
      on_exit(fn -> GoodBase.Horde.terminate_child(pid) end)

      ref = Process.monitor(pid)
      assert :ok = mod.stop(id)
      assert_receive {:DOWN, ^ref, :process, ^pid, _reason}

      key = Durex.Key.build(mod, id)
      assert {:ok, payload} = DurexStore.read(key)
      assert is_binary(payload)
    end

    test "generates a compilable Durex-backed cluster singleton", %{tmp_dir: tmp_dir} do
      unique = System.unique_integer([:positive])
      mod_name = "GenUserApp#{unique}.DurableReconciler"
      key = "durable_reconciler_#{unique}"
      rel_path = Macro.underscore(mod_name)

      File.cd!(tmp_dir, fn ->
        assert :ok =
                 HordeWorker.run([
                   mod_name,
                   "--app",
                   "my_app",
                   "--singleton",
                   "--durex",
                   "--key",
                   key
                 ])
      end)

      worker_path = Path.join([tmp_dir, "apps/my_app/lib", "#{rel_path}.ex"])
      test_path = Path.join([tmp_dir, "apps/my_app/test", "#{rel_path}_test.exs"])

      assert File.read!(worker_path) =~ "def checkpoint_key(_state), do: Atom.to_string(@key)"
      assert File.read!(test_path) =~ "use GoodBase.DataCase, async: false"
      Code.string_to_quoted!(File.read!(test_path))

      [{mod, _}] = compile_and_cleanup!(worker_path)

      assert {:ok, pid} = mod.ensure_started()
      on_exit(fn -> GoodBase.Horde.terminate_child(pid) end)

      assert mod.whereis() == pid
    end
  end

  describe "validation" do
    test "refuses to generate into upstream apps", %{tmp_dir: tmp_dir} do
      File.cd!(tmp_dir, fn ->
        for upstream <-
              ~w(goodbase goodbase_web goodbase_issues goodbase_runtime goodbase_support goodbase_analytics goodbase_webhooks goodbase_realtime goodbase_search) do
          assert_raise Mix.Error, ~r/refusing to generate into upstream app/, fn ->
            HordeWorker.run(["MyApp.Worker", "--app", upstream])
          end
        end
      end)
    end

    test "rejects invalid module names, missing app dir, bad keys, and unknown flags", %{
      tmp_dir: tmp_dir
    } do
      File.cd!(tmp_dir, fn ->
        assert_raise Mix.Error, ~r/invalid module name/, fn ->
          HordeWorker.run(["not_pascal", "--app", "my_app"])
        end

        assert_raise Mix.Error, ~r/expected a single module name/, fn ->
          HordeWorker.run(["--app", "my_app"])
        end

        assert_raise Mix.Error, ~r/does not exist/, fn ->
          HordeWorker.run(["MyApp.Worker", "--app", "missing_app"])
        end

        assert_raise Mix.Error, ~r/invalid --key/, fn ->
          HordeWorker.run(["MyApp.Worker", "--app", "my_app", "--key", "BadKey"])
        end

        assert_raise Mix.Error, ~r/unknown option/, fn ->
          HordeWorker.run(["MyApp.Worker", "--app", "my_app", "--nope"])
        end
      end)
    end
  end
end
