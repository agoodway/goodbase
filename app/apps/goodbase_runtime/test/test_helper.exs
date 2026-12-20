ExUnit.start()

if Process.whereis(GoodBase.Repo) do
  Ecto.Adapters.SQL.Sandbox.mode(GoodBase.Repo, :manual)

  Ecto.Adapters.SQL.Sandbox.unboxed_run(GoodBase.Repo, fn ->
    GoodBase.Repo.query!(
      "SELECT runtime_access_partition((now() AT TIME ZONE 'UTC')::date + n) FROM generate_series(-1, 1) n"
    )
  end)
end

# Runtime measures queries across the whole VM. The plugin reconciler queries shortly after
# any binding changes, so hold it for this suite and release it for later umbrella apps.
reconciler = GoodBase.Plugins.Reconciler

if Process.whereis(reconciler) do
  :ok = :sys.suspend(reconciler)
  ExUnit.after_suite(fn _ -> if Process.whereis(reconciler), do: :sys.resume(reconciler) end)
end
