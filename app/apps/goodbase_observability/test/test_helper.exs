Code.require_file("fixtures/metrics_database.exs", __DIR__)
ExUnit.start()
GoodBase.TestEnv.isolate_host_plugins()

# A product that admits Observability has it running already. These tests start
# their own, so stop the host's plugin processes until the suite ends.
for tree <- [GoodBase.Plugins.Runtime, GoodBase.Plugins.Runtime.Web], Process.whereis(tree) do
  ids = for {id, _, _, _} <- Supervisor.which_children(tree), do: id
  for id <- ids, do: :ok = Supervisor.terminate_child(tree, id)
  ExUnit.after_suite(fn _ -> for id <- ids, do: Supervisor.restart_child(tree, id) end)
end
