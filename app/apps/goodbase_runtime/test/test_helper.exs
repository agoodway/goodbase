# config/test.exs labels the build. To cover an unlabeled one, run
# GOODBASE_BUILD_ID= mix test --only unverified_build
ExUnit.start(exclude: [:unverified_build])

if Process.whereis(GoodBase.Repo) do
  Ecto.Adapters.SQL.Sandbox.mode(GoodBase.Repo, :manual)

  Ecto.Adapters.SQL.Sandbox.unboxed_run(GoodBase.Repo, fn ->
    GoodBase.Repo.query!(
      "SELECT runtime_access_partition((now() AT TIME ZONE 'UTC')::date + n) FROM generate_series(-1, 1) n"
    )
  end)
end

# Runtime measures queries across the whole VM. The plugin reconciler queries shortly after
# any binding changes and the OAuth disconnect worker polls every 15 seconds, so hold both for
# this suite and release them for later umbrella apps.
disconnects =
  if Process.whereis(GoodBaseWeb.Supervisor) do
    for {GoodBaseWeb.OauthDisconnects, pid, _, _} when is_pid(pid) <-
          Supervisor.which_children(GoodBaseWeb.Supervisor),
        do: pid
  end

for worker <- [Process.whereis(GoodBase.Plugins.Reconciler) | List.wrap(disconnects)], worker do
  :ok = :sys.suspend(worker)
  ExUnit.after_suite(fn _ -> if Process.alive?(worker), do: :sys.resume(worker) end)
end
