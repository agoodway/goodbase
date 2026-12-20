import ExUnit.Assertions

[build] = System.argv()
assert File.read!("apps/goodbase_runtime/mix.exs") == ""
Mix.start()
{:ok, _} = Application.ensure_all_started(:telemetry)
env = String.to_existing_atom(build)
Mix.env(env)
Code.require_file("mix.exs")
Code.compile_file("../../../lib/goodbase/runtime/local.ex", __DIR__)
Code.compile_file("../../../lib/goodbase/runtime/application.ex", __DIR__)

System.put_env(%{
  "DATABASE_URL" => "ecto://localhost/unused",
  "SECRET_KEY_BASE" => String.duplicate("a", 64),
  "MAILER_ADAPTER" => "disabled"
})

read_config = fn ->
  config = Config.Reader.read!("config/config.exs", env: env, target: :host)
  active = config[:goodbase][:active_apps]
  release = GoodBase.Umbrella.MixProject.project()[:releases][:goodbase][:applications]
  assert release == Enum.map(active, &{&1, :permanent})
  Application.put_env(:goodbase, :active_apps, active)
  config
end

runtime = fn ->
  Config.Reader.read!("config/runtime.exs", env: env, target: :host, imports: :disabled)
end

boot = fn enabled, expect_generation ->
  Application.put_env(:goodbase_runtime, :local_enabled, enabled)
  {:ok, root} = GoodBase.Runtime.Application.start(:normal, [])

  if expect_generation do
    assert [{GoodBase.Runtime.Generation, generation, :supervisor, _}] =
             Supervisor.which_children(root)

    assert is_pid(generation)
    assert is_pid(Process.whereis(GoodBase.Runtime.Workers))
  else
    assert Supervisor.which_children(root) == []
    refute Process.whereis(GoodBase.Runtime.Workers)
  end

  Supervisor.stop(root)
end

assert :goodbase_runtime in GoodBase.UmbrellaApps.upstream_apps()
assert read_config.()[:goodbase_runtime][:local_enabled] == false
assert read_config.()[:goodbase_runtime][:history_enabled] == false
assert runtime.()[:goodbase_runtime][:history_enabled] == false
assert runtime.()[:goodbase_runtime][:local_enabled] == false
boot.(false, false)

if env == :dev do
  File.write!(".env", "GOODBASE_RUNTIME=1\nGOODBASE_RUNTIME_HISTORY=1\n")
  assert runtime.()[:goodbase_runtime][:history_enabled] == false
  refute System.get_env("GOODBASE_RUNTIME_HISTORY")
  assert runtime.()[:goodbase_runtime][:local_enabled] == false
  refute System.get_env("GOODBASE_RUNTIME")
  assert runtime.()[:goodbase_runtime][:local_enabled] == false
  System.put_env("GOODBASE_RUNTIME", "true")
  assert runtime.()[:goodbase_runtime][:local_enabled] == false
end

System.delete_env("GOODBASE_RUNTIME")
System.put_env("GOODBASE_RUNTIME_HISTORY", "1")
assert runtime.()[:goodbase_runtime][:history_enabled] == false
System.delete_env("GOODBASE_RUNTIME_HISTORY")
System.put_env("GOODBASE_RUNTIME", "1")
assert runtime.()[:goodbase_runtime][:history_enabled] == false
System.put_env("GOODBASE_RUNTIME_HISTORY", "true")
assert runtime.()[:goodbase_runtime][:history_enabled] == false
System.put_env("GOODBASE_RUNTIME_HISTORY", "1")
assert runtime.()[:goodbase_runtime][:history_enabled] == (env == :dev)
enabled = runtime.()[:goodbase_runtime][:local_enabled]
assert enabled == (env == :dev)
boot.(enabled, env == :dev)
if env != :dev, do: boot.(true, false)

if env == :prod do
  alias GoodBase.Runtime.{Identity, Observation, Tracing}

  :ets.new(Identity, [:named_table, :protected])
  :ets.insert(Identity, {:identity, %{runtime_id: "unexpected"}})
  Application.put_env(:goodbase_runtime, Tracing, enabled: true, applications: [:goodbase])
  assert Identity.current() == {:error, :disabled}
  assert Observation.Views.start_link(enabled: true) == :ignore
  assert Tracing.Manager.start_link(enabled: true) == :ignore
  assert %{features: [], children: []} = Tracing.composition()
end

System.put_env("RELEASE_NAME", "goodbase")
assert runtime.()[:goodbase_runtime][:local_enabled] == false
assert runtime.()[:goodbase_runtime][:history_enabled] == false
System.delete_env("RELEASE_NAME")

for selection <- [[only: [:goodbase, :goodbase_web]], [exclude: [:goodbase_runtime]], :removed] do
  if selection == :removed do
    File.rm!("user_apps.exs")
    File.rm!("apps/goodbase_runtime/mix.exs")
    File.rmdir!("apps/goodbase_runtime")
  else
    File.write!("user_apps.exs", inspect(selection))
  end

  config = read_config.()
  assert config[:goodbase][:active_apps] == [:goodbase, :goodbase_web]
  refute Keyword.has_key?(config, :goodbase_runtime)
  refute Keyword.has_key?(runtime.(), :goodbase_runtime)
end
