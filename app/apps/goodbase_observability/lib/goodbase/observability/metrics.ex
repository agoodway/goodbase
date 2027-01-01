defmodule GoodBase.Observability.Metrics do
  @moduledoc "Owns the observed operation metric definitions for the lifetime of the enabled runtime."
  use GenServer
  alias GoodBase.Features
  alias GoodBaseWeb.Telemetry, as: Registry

  @outcomes GoodBase.Instrumentation.outcomes() ++ [:exception]

  @doc "Registers metrics with the existing Phoenix metrics list."
  @spec start_link(term()) :: GenServer.on_start()
  def start_link(_), do: GenServer.start_link(__MODULE__, nil)

  @impl true
  def init(nil) do
    Process.flag(:trap_exit, true)
    :ok = Registry.register_metrics(__MODULE__, :goodbase_observability)
    {:ok, nil}
  end

  @impl true
  def terminate(_, _), do: Registry.unregister_metrics(:goodbase_observability)

  @doc """
  Counts terminal calls of the operations `GoodBase.Features.observed/0`
  lists. An event that names any other operation is dropped, so only
  catalog names become labels.
  """
  @spec metrics() :: list()
  def metrics do
    for phase <- [:stop, :exception] do
      Telemetry.Metrics.counter([:goodbase, :operation, phase, :count],
        measurement: fn _ -> 1 end,
        keep: &observed?/1,
        tags: [:operation, :revision, :outcome],
        tag_values: &%{operation: &1.name, revision: &1.revision, outcome: &1.outcome}
      )
    end
  end

  defp observed?(%{
         name: name,
         impersonating?: false,
         version: 1,
         revision: revision,
         outcome: outcome
       })
       when outcome in @outcomes,
       do: Features.slot(name, revision) != :error

  defp observed?(_), do: false
end
