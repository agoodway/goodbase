defmodule GoodBase.Runtime.ApplicationTest do
  use ExUnit.Case, async: true

  @moduletag :tmp_dir
  @umbrella Path.expand("../../../../..", __DIR__)
  @boot Path.expand("../../fixtures/app/boot_helper.exs", __DIR__)

  for env <- [:dev, :test, :prod] do
    @env env
    @tag skip: (env == :dev and :os.type() != {:unix, :linux}) && "Local Runtime requires Linux"
    test "selection and boot in a #{env} build", %{tmp_dir: root} do
      on_exit(fn -> File.rm_rf!(root) end)
      File.mkdir_p!(Path.join(root, "config"))

      for file <- [
            "mix.exs",
            "umbrella_apps.exs",
            "uuid_compat.exs",
            "config/config.exs",
            "config/runtime.exs",
            "config/#{@env}.exs"
          ] do
        File.cp!(Path.join(@umbrella, file), Path.join(root, file))
      end

      for app <- ~w(goodbase goodbase_web goodbase_runtime) do
        dir = Path.join([root, "apps", app])
        File.mkdir_p!(dir)
        File.touch!(Path.join(dir, "mix.exs"))
      end

      args = [
        "--erl",
        "+S 2:2",
        "-pa",
        Application.app_dir(:dotenvy, "ebin"),
        "-pa",
        Application.app_dir(:telemetry, "ebin"),
        "-pa",
        Application.app_dir(:goodbase_runtime, "ebin"),
        @boot,
        Atom.to_string(@env)
      ]

      clean_env =
        for {key, _} <- System.get_env(), key not in ["PATH", "HOME", "LANG"], do: {key, nil}

      {output, status} =
        System.cmd(System.find_executable("elixir"), args,
          cd: root,
          env: clean_env,
          stderr_to_stdout: true
        )

      assert status == 0, output
    end
  end
end
