defmodule GoodBase.ActivationPeer do
  @moduledoc false
  alias GoodBase.Plugins.{Activation, Reconciler}
  alias GoodBase.Repo

  def boot(opts, entries) do
    for app <- [:elixir, :ecto_sql, :postgrex, :phoenix_pubsub],
        do: Application.ensure_all_started(app)

    Application.put_env(
      :goodbase,
      Repo,
      opts |> Keyword.drop([:pool, :name]) |> Keyword.put(:log, false)
    )

    Application.put_env(:goodbase, Activation, catalog: __MODULE__, live: __MODULE__)
    Application.put_env(:goodbase, :peer_entries, entries)

    children = [
      Repo,
      Supervisor.child_spec({Phoenix.PubSub, name: GoodBase.PubSub}, id: GoodBase.PubSub),
      GoodBase.Plugins.Supervisor
    ]

    {:ok, pid} = Supervisor.start_link(children, strategy: :one_for_one, name: __MODULE__)
    Process.unlink(pid)
    Reconciler.repair()
  end

  def entries, do: Application.get_env(:goodbase, :peer_entries)
  def ready?(_, _), do: true

  def child_spec(args),
    do: %{id: __MODULE__, start: {__MODULE__, :start_link, [args]}, restart: :temporary}

  def start_link(%{scope: :cluster, fence: fence}),
    do: Agent.start_link(fn -> fence end, name: :cluster_pool)

  def start_link({ref, key, name}), do: Agent.start_link(fn -> {ref, key} end, name: name)

  def restart(child) do
    :ok = Supervisor.terminate_child(__MODULE__, child)
    {:ok, _} = Supervisor.restart_child(__MODULE__, child)
    :ok
  end

  def effect(ref) do
    ctx = GoodBase.HooksFixtures.account(ref.account_id)
    Activation.with_effect(ctx, ref, "updated", fn _ -> :unexpected end)
  end

  def await_subscription do
    deadline = System.monotonic_time(:millisecond) + 8000
    wait_for_subscription(deadline)
  end

  defp wait_for_subscription(deadline) do
    subscriptions = Registry.lookup(GoodBase.PubSub, "goodbase:plugins")

    cond do
      List.keymember?(subscriptions, Process.whereis(Reconciler), 0) ->
        # The reconciler subscribes before it starts children, so let that sweep finish.
        _ = :sys.get_state(Reconciler)
        :ok

      System.monotonic_time(:millisecond) >= deadline ->
        :timeout

      true ->
        receive do
        after
          20 -> wait_for_subscription(deadline)
        end
    end
  end

  def assert_live(ref) do
    # The sweep subscribes before starting children. Wait for its reply before reading the registry.
    %{children: 1, degraded: false} = Reconciler.status()
    [{pid, _}] = Registry.lookup(GoodBase.Plugins.Registry, {ref, :live, "updated"})
    {^ref, "updated"} = Agent.get(pid, & &1)
    [] = Registry.lookup(GoodBase.Plugins.Registry, {ref, :worker, "sweep"})
    :ok
  end

  def hint_and_wait(ref) do
    [{pid, _}] = Registry.lookup(GoodBase.Plugins.Registry, {ref, :live, "updated"})
    monitor = Process.monitor(pid)
    for revision <- [2, 1, 1], do: Reconciler.notify(ref.account_id, ref.plugin_id, revision)

    receive do
      {:DOWN, ^monitor, :process, ^pid, _} -> :stopped
    after
      2000 -> :timeout
    end
  end
end
