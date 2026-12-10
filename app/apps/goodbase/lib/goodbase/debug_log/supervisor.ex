defmodule GoodBase.DebugLog.Supervisor do
  @moduledoc """
  Supervises the debug log's processes: the writer and the retention prune.

  `GoodBase.Application` always lists it, after the settings cache, and it
  starts only when the `:enabled` setting is true; otherwise `init/1` returns
  `:ignore`. With it stopped no telemetry handler is attached and nothing is
  pruned, so capture costs nothing. When a superadmin switches capture on or
  off, `sync/0` starts or stops it.
  """
  use Supervisor

  alias GoodBase.DebugLog.{Retention, Settings, Writer}

  @doc "Starts the supervisor, or returns `:ignore` when the debug log is disabled."
  @spec start_link(keyword()) :: Supervisor.on_start()
  def start_link(opts \\ []) do
    Supervisor.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Starts or stops this supervisor under `GoodBase.Supervisor` to match the
  `:enabled` setting.
  """
  @spec sync() :: :ok
  def sync do
    running? = is_pid(Process.whereis(__MODULE__))

    cond do
      Settings.get(:enabled) and not running? ->
        {:ok, _pid} = Supervisor.restart_child(GoodBase.Supervisor, __MODULE__)
        :ok

      not Settings.get(:enabled) and running? ->
        Supervisor.terminate_child(GoodBase.Supervisor, __MODULE__)

      true ->
        :ok
    end
  end

  @impl true
  def init(_opts) do
    if Settings.get(:enabled) do
      :ok = Settings.validate!()

      Supervisor.init([Writer, Retention], strategy: :one_for_one)
    else
      :ignore
    end
  end
end
