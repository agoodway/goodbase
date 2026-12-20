defmodule GoodBaseWeb.PackageHostTest do
  use ExUnit.Case, async: false

  alias GoodBase.TestEnv
  alias GoodBaseWeb.LiveDashboard

  @moduletag :tmp_dir
  @runtime Path.expand("../../../../config/runtime.exs", __DIR__)

  test "dashboard compile inputs agree with admission after installation and removal" do
    owners = [media: {:media_plugin, Enum}]
    pages = [media: Enum]
    present = %{by_id: %{"plugin" => %{app: :media_plugin}}}
    empty = %{by_id: %{}}
    assert :ok = LiveDashboard.verify!(present, owners, pages, [])
    assert :ok = LiveDashboard.verify!(empty, owners, [media: false], [])
    assert :ok = LiveDashboard.verify!(empty, owners, pages, [:media_plugin])
    assert_raise ArgumentError, fn -> LiveDashboard.verify!(empty, owners, pages, []) end
    assert_raise ArgumentError, fn -> LiveDashboard.verify!(present, owners, [], []) end
  end

  test "loaded packages need admission and use the same runtime settings as umbrella apps", %{
    tmp_dir: dir
  } do
    path = Path.join(dir, "runtime.exs")
    File.cp!(@runtime, path)
    apps = [:goodbase_runtime]

    vars = %{
      "GOODBASE_RUNTIME" => "1"
    }

    previous = Map.new(vars, fn {name, _} -> {name, System.get_env(name)} end)

    on_exit(fn ->
      for {name, value} <- previous do
        if value, do: System.put_env(name, value), else: System.delete_env(name)
      end
    end)

    System.put_env(vars)
    read = fn -> Config.Reader.read!(path, env: :dev, target: :host, imports: :disabled) end
    TestEnv.put_env_on_exit(:goodbase, :active_apps, [])
    TestEnv.put_env_on_exit(:goodbase, :extra_plugins, [])
    absent = read.()
    refute absent[:goodbase_runtime]

    selected = Enum.filter(apps, &(Application.spec(&1) != nil))
    Application.put_env(:goodbase, :extra_plugins, packages: Enum.map(apps, &%{app: &1}))
    packaged = read.()
    Application.put_env(:goodbase, :extra_plugins, [])
    Application.put_env(:goodbase, :active_apps, selected)
    umbrella = read.()

    assert packaged[:goodbase_runtime] == umbrella[:goodbase_runtime]
    if :goodbase_runtime in selected, do: assert(packaged[:goodbase_runtime][:local_enabled])
  end
end
