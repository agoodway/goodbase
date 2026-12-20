defmodule RealtimePeer do
  def boot(repo, resources) do
    for app <- [:postgrex, :ecto_sql, :phoenix_pubsub],
        do: {:ok, _} = Application.ensure_all_started(app)

    Application.put_env(:goodbase, GoodBase.Repo, Keyword.delete(repo, :pool))
    Application.put_env(:goodbase_realtime, :resources, resources)

    {:ok, pid} =
      Supervisor.start_link([GoodBase.Repo, {Phoenix.PubSub, name: GoodBase.PubSub}],
        strategy: :one_for_one
      )

    Process.unlink(pid)
    :ok
  end
end
