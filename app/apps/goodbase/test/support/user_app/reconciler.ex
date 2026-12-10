defmodule UserApp.Reconciler do
  @moduledoc """
  Reference cluster singleton Horde worker as a user app would write it.

  Runs a single instance across the cluster under `GoodBase.Horde.DynamicSupervisor`
  with `restart: :permanent` so Horde restarts it on a surviving node if its host
  leaves the cluster.
  """

  use GenServer, restart: :permanent, shutdown: 10_000

  @key :user_app_reconciler

  @doc "Returns the Horde registry `:via` tuple for the reconciler singleton."
  @spec via() :: GenServer.name()
  def via, do: GoodBase.Horde.via(@key)

  @doc "Returns the running reconciler pid, or `nil`."
  @spec whereis() :: pid() | nil
  def whereis, do: GoodBase.Horde.whereis(@key)

  @doc "Starts the reconciler registered in `GoodBase.Horde.Registry`."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: via())
  end

  @doc "Starts the singleton under `GoodBase.Horde` if not already running."
  @spec ensure_started(keyword()) :: {:ok, pid()} | {:error, term()}
  def ensure_started(opts \\ []) do
    child_spec = Supervisor.child_spec({__MODULE__, opts}, id: @key)
    GoodBase.Horde.ensure_started(@key, child_spec)
  end

  @doc "Runs one reconciliation pass synchronously and returns the updated run count."
  @spec run_now() :: non_neg_integer()
  def run_now, do: GenServer.call(via(), :run_now)

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    {:ok, %{runs: 0, on_run: Keyword.get(opts, :on_run)}}
  end

  @impl true
  def handle_call(:run_now, _from, state) do
    runs = state.runs + 1
    if is_function(state.on_run, 1), do: state.on_run.(runs)
    {:reply, runs, %{state | runs: runs}}
  end

  @impl true
  def terminate(_reason, _state), do: :ok
end
