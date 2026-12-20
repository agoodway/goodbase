defmodule GoodBase.DataMigration.Consumers.PluginSync do
  @moduledoc "Reconciles the packaged plugin catalog after rollout, including an empty catalog."
  use GoodBase.DataMigration,
    owner: "goodbase.plugin_sync",
    version: 1,
    phase: :post_deploy,
    policy: :per_release,
    mode: :reconcile

  alias GoodBase.DataMigration.Context
  alias GoodBase.Plugins
  alias GoodBase.Plugins.{Deployment, Host}

  @impl true
  def run_batch(ctx, _, _) do
    result = reconcile(ctx)
    if Process.get(__MODULE__) != nil, do: Process.put(__MODULE__, result)

    case result do
      {:ok, _} -> {:done, 1}
      {:retry, _} -> {:retry, :plugin_sync_busy}
      {:error, _} -> {:error, :plugin_sync_failed}
    end
  end

  @doc "Returns the phase result and the local reconciliation result (nil when skipped)."
  @spec with_report((-> term())) :: {term(), tuple() | nil}
  def with_report(fun) do
    previous = Process.put(__MODULE__, :waiting)

    try do
      result = fun.()
      report = Process.get(__MODULE__)
      {result, if(report != :waiting, do: report)}
    after
      if previous, do: Process.put(__MODULE__, previous), else: Process.delete(__MODULE__)
    end
  end

  @doc "Use without a claim only under the standalone release guard."
  @spec reconcile(Context.t() | nil) :: {:ok | :retry | :error, map()}
  def reconcile(ctx \\ nil) do
    Plugins.with_candidate(Deployment.catalog!(), fn -> sync(ctx) end)
  end

  defp sync(nil), do: Host.reconcile()

  defp sync(ctx) do
    Host.reconcile(fn operation ->
      Context.with_claim(ctx, fn _run -> operation.() end)
    end)
  end
end
