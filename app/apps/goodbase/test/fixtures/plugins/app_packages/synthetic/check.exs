alias GoodBase.Plugins.{Deployment, Runtime}
catalog = Deployment.catalog!()
[mode] = System.argv()
sockets = GoodBaseWeb.Endpoint.plugin_sockets()
:ok = GoodBaseWeb.PluginEndpoint.verify_sockets!(catalog, sockets)

if mode == "absent" do
  [] = sockets
  false = Map.has_key?(catalog.by_id, "compat.proof")
  false = Code.ensure_loaded?(Proof.Entry)
else
  [_] = sockets
  rows = catalog.by_id["compat.proof"].registrations
  22 = length(Enum.uniq_by(rows, & &1.kind))
  8000 = Runtime.shutdown_ms!(catalog)
  1 = Enum.count(GoodBase.Workloads.Catalog.list(catalog), &(&1 == :compat_proof))

  true =
    GoodBase.Plugins.candidate().by_id["compat.proof"].contract_id ==
      catalog.by_id["compat.proof"].contract_id
end

IO.puts("verified " <> mode)
