defmodule GoodBase.DebugLog.Supervisor do
  @moduledoc """
  Supervises the debug log's processes: the writer and the retention prune.

  `GoodBase.Application` starts it after the Repo, and only when the
  `:enabled` setting is true (see `children/0`). With it stopped no telemetry
  handler is attached and nothing is pruned, so capture costs nothing.
  """
  use Supervisor

  alias GoodBase.DebugLog.{Retention, Settings, Writer}

  @doc "Starts the supervisor."
  @spec start_link(keyword()) :: Supervisor.on_start()
  def start_link(opts \\ []) do
    Supervisor.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  The child list for `GoodBase.Application`: this supervisor when the debug
  log is enabled, nothing otherwise.
  """
  @spec children() :: [module()]
  def children do
    if Settings.get(:enabled), do: [__MODULE__], else: []
  end

  @impl true
  def init(_opts) do
    :ok = Settings.validate!()

    Supervisor.init([Writer, Retention], strategy: :one_for_one)
  end
end
