defmodule CDCObservations do
  @moduledoc false
  @compile {:no_warn_undefined, CDCPackage}
  alias GoodBase.{Plugins, Repo, Workloads}

  def run(scenario) do
    catalog = Plugins.catalog()
    active = scenario in ["fresh", "upgrade"]
    ^active = Map.has_key?(catalog.by_id, "goodbase.cdc")
    keys = Workloads.Catalog.list(catalog)
    ^active = :goodbase_cdc in keys
    Application.put_env(:goodbase, PgFlow, repo: Repo, max_concurrency: 10)

    if active do
      Code.require_file(
        "package_helper.exs",
        Path.expand("../../../../../../goodbase_cdc/test/fixtures/package", __DIR__)
      )
    else
      nil = Process.whereis(GoodBase.CDC.Supervisor)
      nil = Process.whereis(GoodBase.CDC.Reader)
      false = GoodBase.CDC.Triggers.ActionJob in GoodBase.PgFlow.runtime_opts()[:jobs]
      if scenario == "removed", do: false = Code.ensure_loaded?(GoodBase.CDC.Plugin)
    end

    registrations =
      for plugin <- Map.values(catalog.by_id),
          plugin.app == :goodbase_cdc,
          row <- plugin.registrations,
          do: row

    [] = Enum.reject(registrations, &(&1.kind in [:runtime, :workload_source]))
    for dir <- ~w(assets priv/static), do: [] = Path.wildcard("deps/goodbase_cdc/#{dir}/**/*")

    rows =
      for profile <- ~w(minimal expanded peer_absent peer_present override_false), into: %{} do
        {selected, consumers, assertions} =
          if active do
            CDCPackage.observe(profile, keys)
          else
            {[], [],
             %{
               startup: "absent",
               registered: :goodbase_cdc in Application.fetch_env!(:goodbase, :active_apps)
             }}
          end

        {profile,
         %{
           suffix: "cdc",
           profile: profile,
           selected_keys: selected,
           consumers: consumers,
           migrations: if(active, do: migrations(), else: []),
           assertions: assertions,
           routes: [],
           permissions: [],
           hooks: [],
           assets: []
         }}
      end

    if active, do: CDCPackage.exercise(keys)
    rows
  end

  defp migrations do
    for file <- Path.wildcard(Application.app_dir(:goodbase_cdc, "priv/repo/migrations/*.exs")) do
      {version, _} = Integer.parse(Path.basename(file))

      [[^version]] =
        Repo.query!("SELECT version FROM schema_migrations WHERE version=$1", [version]).rows

      hash = Base.encode16(:crypto.hash(:sha256, File.read!(file)), case: :lower)
      "GoodBase.Repo/#{version}/#{hash}"
    end
  end
end

[scenario, output] = System.argv()
File.write!(output, Jason.encode!(CDCObservations.run(scenario)))
