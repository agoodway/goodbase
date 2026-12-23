ExUnit.start(exclude: [:logical])

# Admit CDC for this suite only. Upstream config leaves admission to the host.
Application.put_env(
  :goodbase,
  :extra_plugins,
  Keyword.put(Application.get_env(:goodbase, :extra_plugins, []), :cdc, %{
    id: "goodbase.cdc",
    app: :goodbase_cdc,
    entry: GoodBase.CDC.Plugin,
    activation: :installation,
    grants: [],
    allowed_kinds: [:workload_source, :pgflow_group, :runtime]
  })
)

{:ok, _} =
  Ecto.Adapters.SQL.Sandbox.unboxed_run(GoodBase.Repo, fn ->
    GoodBase.Hooks.validate!()
    :ok = GoodBase.Plugins.Runtime.repair(GoodBase.Plugins.catalog())
    GoodBase.Plugins.Host.sync()
  end)

# The sync commits outside the sandbox, and core's plugin sync tests expect no other installation.
ExUnit.after_suite(fn _ ->
  Ecto.Adapters.SQL.Sandbox.unboxed_run(GoodBase.Repo, fn ->
    GoodBase.Repo.query!("DELETE FROM plugin_installations WHERE plugin_id = 'goodbase.cdc'")
  end)
end)

Ecto.Adapters.SQL.Sandbox.mode(GoodBase.Repo, :manual)
