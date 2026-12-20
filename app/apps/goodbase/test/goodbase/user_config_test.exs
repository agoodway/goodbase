defmodule GoodBase.UserConfigTest do
  use ExUnit.Case, async: false

  alias GoodBase.TestEnv
  alias GoodBase.Umbrella.MixProject

  @moduletag :tmp_dir
  @umbrella_root Path.expand("../../../..", __DIR__)
  @config_dir Path.join(@umbrella_root, "config")
  @upstream_config_files ~w(config.exs dev.exs test.exs prod.exs runtime.exs)

  setup %{tmp_dir: tmp_dir} do
    on_exit(fn -> File.rm_rf!(tmp_dir) end)
    :ok
  end

  defp setup_isolated_umbrella!(tmp_dir) do
    TestEnv.put_env_on_exit(:goodbase, :active_apps, [])
    config_dir = Path.join(tmp_dir, "config")
    File.mkdir_p!(config_dir)

    for file <- @upstream_config_files do
      File.cp!(Path.join(@config_dir, file), Path.join(config_dir, file))
    end

    File.cp!(
      Path.join(@umbrella_root, "umbrella_apps.exs"),
      Path.join(tmp_dir, "umbrella_apps.exs")
    )

    for app <- GoodBase.UmbrellaApps.all_apps(@umbrella_root) do
      app_dir = Path.join([tmp_dir, "apps", Atom.to_string(app)])
      File.mkdir_p!(app_dir)
      File.touch!(Path.join(app_dir, "mix.exs"))
    end

    %{
      config_dir: config_dir,
      config_path: Path.join(config_dir, "config.exs"),
      runtime_path: Path.join(config_dir, "runtime.exs")
    }
  end

  describe "layered compile-time user config" do
    test "user_app.exs loads before env config while user_app.<env>.exs overrides env config", %{
      tmp_dir: tmp_dir
    } do
      %{config_dir: config_dir, config_path: config_path} = setup_isolated_umbrella!(tmp_dir)

      File.write!(Path.join(config_dir, "user_app.exs"), """
      import Config
      config :goodbase_web, :cors_origins, ["https://from-base-user-app.test"]
      config :goodbase_web, :brand, name: "ProductBase", mark: "PB"
      """)

      File.write!(Path.join(config_dir, "user_app.dev.exs"), """
      import Config
      config :goodbase_web, :cors_origins, ["http://localhost:5173"]
      """)

      {test_config, _} = Config.Reader.read_imports!(config_path, env: :test, target: :host)
      assert get_in(test_config, [:goodbase_web, :cors_origins]) == ["http://allowed.test"]
      assert get_in(test_config, [:goodbase_web, :brand]) == [name: "ProductBase", mark: "PB"]

      {dev_config, _} = Config.Reader.read_imports!(config_path, env: :dev, target: :host)
      assert get_in(dev_config, [:goodbase_web, :cors_origins]) == ["http://localhost:5173"]
      assert get_in(dev_config, [:goodbase_web, :brand]) == [name: "ProductBase", mark: "PB"]

      File.write!(Path.join(config_dir, "user_app.test.exs"), """
      import Config
      config :goodbase_web, :cors_origins, ["http://custom-test.test"]
      """)

      {overridden_test_config, _} =
        Config.Reader.read_imports!(config_path, env: :test, target: :host)

      assert get_in(overridden_test_config, [:goodbase_web, :cors_origins]) == [
               "http://custom-test.test"
             ]
    end
  end

  describe "runtime user config" do
    test "loads config/user_app.runtime.exs with imports: :disabled and merges over runtime.exs",
         %{tmp_dir: tmp_dir} do
      %{config_dir: config_dir, runtime_path: runtime_path} = setup_isolated_umbrella!(tmp_dir)

      File.write!(Path.join(config_dir, "user_app.runtime.exs"), """
      import Config
      config :my_product, :secret_flag, "enabled-at-runtime"
      config :goodbase, GoodBase.DebugLog, retention_days: 90
      """)

      runtime_config =
        Config.Reader.read!(runtime_path, env: :test, target: :host, imports: :disabled)

      assert get_in(runtime_config, [:my_product, :secret_flag]) == "enabled-at-runtime"
      assert get_in(runtime_config, [:goodbase, GoodBase.DebugLog, :retention_days]) == 90
    end

    test "raises loudly when user_app.runtime.exs has a runtime error", %{tmp_dir: tmp_dir} do
      %{config_dir: config_dir, runtime_path: runtime_path} = setup_isolated_umbrella!(tmp_dir)

      File.write!(Path.join(config_dir, "user_app.runtime.exs"), """
      import Config
      raise ArgumentError, "missing required product secret"
      """)

      assert_raise ArgumentError, ~r/missing required product secret/, fn ->
        Config.Reader.read!(runtime_path, env: :test, target: :host, imports: :disabled)
      end
    end

    test "release assembly rejects excluded transitive apps" do
      original = System.get_env("GOODBASE_APPS")
      excluded = System.get_env("GOODBASE_EXCLUDE_APPS")

      on_exit(fn ->
        restore_env("GOODBASE_APPS", original)
        restore_env("GOODBASE_EXCLUDE_APPS", excluded)
      end)

      System.delete_env("GOODBASE_EXCLUDE_APPS")
      System.put_env("GOODBASE_APPS", "goodbase,goodbase_web")
      release = %Mix.Release{applications: %{goodbase: [], goodbase_web: []}}
      assert ^release = before_assembly(release)

      for app <- GoodBase.UmbrellaApps.all_apps(@umbrella_root) -- [:goodbase, :goodbase_web] do
        inconsistent = put_in(release.applications[app], [])

        assert_raise Mix.Error, ~r/excluded umbrella app #{app}/, fn ->
          before_assembly(inconsistent)
        end
      end
    end

    test "combined release leaves UUID to elixir_uuid without rewriting dependencies", %{
      tmp_dir: dir
    } do
      uuid = [vsn: ~c"1.1.8", modules: [UUID], applications: [:kernel, :stdlib, :elixir]]
      apps = %{uuid: uuid, elixir_uuid: [vsn: ~c"1.2.1", modules: [UUID]]}
      release = %Mix.Release{path: Path.join(dir, "release"), applications: apps}
      staged = before_assembly(release).applications
      assert staged.elixir_uuid == apps.elixir_uuid
      assert staged.uuid[:modules] == []
      ebin = Path.join(staged.uuid[:path], "ebin")
      on_exit(fn -> Code.delete_path(ebin) end)
      assert :code.where_is_file(~c"uuid.app") == String.to_charlist(Path.join(ebin, "uuid.app"))
      assert File.ls!(ebin) == ["uuid.app"]
      assert {:ok, [{:application, :uuid, props}]} = :file.consult(Path.join(ebin, "uuid.app"))
      assert props == Keyword.replace!(uuid, :modules, [])
      single = %{release | applications: %{uuid: uuid}}
      assert before_assembly(single) == single
    end

    defp before_assembly(release) do
      MixProject.project()[:releases][:goodbase][:steps]
      |> Enum.take_while(&(&1 != :assemble))
      |> Enum.reduce(release, fn step, current -> step.(current) end)
    end

    defp restore_env(key, nil), do: System.delete_env(key)
    defp restore_env(key, value), do: System.put_env(key, value)

    test "release step bundles config/user_app.runtime.exs into release.version_path when present",
         %{tmp_dir: tmp_dir} do
      version_path = Path.join(tmp_dir, "releases/0.1.0")
      File.mkdir_p!(version_path)

      release = %Mix.Release{
        name: :goodbase,
        version: "0.1.0",
        path: tmp_dir,
        version_path: version_path
      }

      missing_source = Path.join(tmp_dir, "missing.runtime.exs")

      assert ^release = MixProject.copy_user_runtime_config(release, missing_source)

      refute File.exists?(Path.join(version_path, "user_app.runtime.exs"))

      present_source = Path.join(tmp_dir, "user_app.runtime.exs")
      File.write!(present_source, "import Config\nconfig :my_product, :bundled, true\n")

      assert ^release = MixProject.copy_user_runtime_config(release, present_source)

      assert File.read!(Path.join(version_path, "user_app.runtime.exs")) ==
               File.read!(present_source)
    end
  end

  describe "dev live_reload patterns" do
    test "watches sibling umbrella apps and appends :extra_live_reload_patterns", %{
      tmp_dir: tmp_dir
    } do
      %{runtime_path: runtime_path} = setup_isolated_umbrella!(tmp_dir)
      custom_pattern = ~r"apps/my_custom_app/priv/templates/.*\.eex$"E

      TestEnv.put_env_on_exit(:goodbase_web, :extra_live_reload_patterns, [custom_pattern])

      runtime_config =
        Config.Reader.read!(runtime_path, env: :dev, target: :host, imports: :disabled)

      patterns =
        get_in(runtime_config, [:goodbase_web, GoodBaseWeb.Endpoint, :live_reload, :patterns])

      assert is_list(patterns)

      assert Enum.any?(
               patterns,
               &Regex.match?(&1, "/repo/app/apps/my_app/lib/my_app_web/live/home_live.ex")
             )

      assert Enum.any?(
               patterns,
               &Regex.match?(
                 &1,
                 "/repo/app/apps/goodbase_support/lib/goodbase/support_web/live/index.html.heex"
               )
             )

      refute Enum.any?(
               patterns,
               &Regex.match?(&1, "/repo/app/apps/my_app/test/my_app_test.exs")
             )

      refute Enum.any?(
               patterns,
               &Regex.match?(&1, "/repo/app/apps/goodbase_web/lib/goodbase_web/endpoint.ex")
             )

      assert custom_pattern in patterns
    end
  end
end
