defmodule GoodBase.SeedsTest do
  use ExUnit.Case, async: false

  alias GoodBase.Seeds
  alias GoodBase.TestEnv

  defmodule SeedOne do
    def run do
      send(Process.whereis(:goodbase_seeds_test_receiver), {:seed_module, :one})
      :ok
    end
  end

  defmodule SeedTwo do
    def run do
      send(Process.whereis(:goodbase_seeds_test_receiver), {:seed_module, :two})
      {:ok, :seeded}
    end
  end

  defmodule FailingSeed do
    def run, do: {:error, :cannot_seed}
  end

  defmodule InvalidSeed do
  end

  setup do
    TestEnv.put_env_on_exit(:goodbase, :extra_seeds, [])
    TestEnv.put_env_on_exit(:goodbase, Seeds, [])
    :ok
  end

  describe "seed_modules/0" do
    test "merges :extra_seeds and GoodBase.Seeds :modules in order and deduplicates" do
      TestEnv.put_env_on_exit(:goodbase, :extra_seeds,
        first: SeedOne,
        disabled: false,
        grouped: [SeedTwo, SeedOne, nil]
      )

      TestEnv.put_env_on_exit(:goodbase, Seeds, modules: [SeedTwo, SeedOne])

      assert Seeds.seed_modules() == [SeedOne, SeedTwo]
    end
  end

  describe "discovered_seed_files/0 and run_user_seeds/0" do
    test "executes configured modules then auto-discovered sibling priv/repo/seeds.exs" do
      Process.register(self(), :goodbase_seeds_test_receiver)

      on_exit(fn ->
        if Process.whereis(:goodbase_seeds_test_receiver) == self() do
          Process.unregister(:goodbase_seeds_test_receiver)
        end
      end)

      unique = System.unique_integer([:positive])
      app_name = :"fake_seed_sibling_#{unique}"
      tmp_root = Path.join(System.tmp_dir!(), "goodbase_seed_app_#{unique}")
      app_dir = Path.join(tmp_root, Atom.to_string(app_name))
      ebin_dir = Path.join(app_dir, "ebin")
      priv_repo = Path.join(app_dir, "priv/repo")
      File.mkdir_p!(ebin_dir)
      File.mkdir_p!(priv_repo)

      app_spec =
        """
        {application, '#{app_name}', [
          {description, "fake sibling app"},
          {vsn, "0.1.0"},
          {modules, []},
          {registered, []},
          {applications, [kernel, stdlib]},
          {env, [{ecto_repos, ['Elixir.GoodBase.Repo']}]}
        ]}.
        """

      File.write!(Path.join(ebin_dir, "#{app_name}.app"), app_spec)

      seed_file = Path.join(priv_repo, "seeds.exs")

      File.write!(seed_file, """
      send(Process.whereis(:goodbase_seeds_test_receiver), {:seed_file, :#{app_name}})
      """)

      ebin_charlist = String.to_charlist(ebin_dir)
      true = :code.add_patha(ebin_charlist)
      :ok = Application.load(app_name)

      on_exit(fn ->
        _ = Application.unload(app_name)
        _ = :code.del_path(ebin_charlist)
        File.rm_rf!(tmp_root)
      end)

      assert Seeds.discovered_seed_files(apps: [app_name, :goodbase]) == [seed_file]

      TestEnv.put_env_on_exit(:goodbase, :extra_seeds, one: SeedOne)
      TestEnv.put_env_on_exit(:goodbase, Seeds, modules: [SeedTwo])

      assert :ok = Seeds.run_user_seeds(apps: [app_name])

      assert_received {:seed_module, :one}
      assert_received {:seed_module, :two}
      assert_received {:seed_file, ^app_name}
    end

    test "raises on missing run/0 or error return from a seed module" do
      TestEnv.put_env_on_exit(:goodbase, Seeds, modules: [InvalidSeed])

      assert_raise ArgumentError, ~r/must export run\/0/, fn ->
        Seeds.run_user_seeds(apps: [])
      end

      TestEnv.put_env_on_exit(:goodbase, Seeds, modules: [FailingSeed])

      assert_raise RuntimeError, ~r/Seed module.*failed.*:cannot_seed/, fn ->
        Seeds.run_user_seeds(apps: [])
      end
    end
  end
end
