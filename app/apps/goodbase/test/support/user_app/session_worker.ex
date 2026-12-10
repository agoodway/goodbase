defmodule UserApp.SessionWorker do
  @moduledoc """
  Reference keyed Horde worker as a user app would write it.

  Demonstrates `GoodBase.Horde.via/1`, `ensure_started/2`, `whereis/1`,
  `terminate_child/1`, and exit trapping for graceful Horde handoff or shutdown.
  """

  use GenServer, restart: :transient, shutdown: 10_000

  @doc "Returns the Horde registry `:via` tuple for `session_id`."
  @spec via(String.t()) :: GenServer.name()
  def via(session_id), do: GoodBase.Horde.via({:user_app_session, session_id})

  @doc "Returns the running worker pid for `session_id`, or `nil`."
  @spec whereis(String.t()) :: pid() | nil
  def whereis(session_id), do: GoodBase.Horde.whereis({:user_app_session, session_id})

  @doc "Starts a session worker registered in `GoodBase.Horde.Registry`."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    session_id = Keyword.fetch!(opts, :session_id)
    GenServer.start_link(__MODULE__, opts, name: via(session_id))
  end

  @doc "Starts the worker for `session_id` under `GoodBase.Horde` if not already running."
  @spec ensure_started(String.t(), keyword()) :: {:ok, pid()} | {:error, term()}
  def ensure_started(session_id, opts \\ []) do
    key = {:user_app_session, session_id}
    start_opts = Keyword.put(opts, :session_id, session_id)
    child_spec = Supervisor.child_spec({__MODULE__, start_opts}, id: key)
    GoodBase.Horde.ensure_started(key, child_spec)
  end

  @doc "Stores `value` under `field` in the worker's in-memory state."
  @spec put_value(String.t(), atom(), term()) :: :ok
  def put_value(session_id, field, value) do
    GenServer.call(via(session_id), {:put, field, value})
  end

  @doc "Returns the worker's current data map."
  @spec get_data(String.t()) :: map()
  def get_data(session_id) do
    GenServer.call(via(session_id), :get_data)
  end

  @doc "Terminates the worker for `session_id` if running."
  @spec stop(String.t()) :: :ok
  def stop(session_id) do
    case whereis(session_id) do
      pid when is_pid(pid) ->
        _ = GoodBase.Horde.terminate_child(pid)
        :ok

      nil ->
        :ok
    end
  end

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)

    state = %{
      session_id: Keyword.fetch!(opts, :session_id),
      data: Keyword.get(opts, :data, %{}),
      on_terminate: Keyword.get(opts, :on_terminate)
    }

    {:ok, state}
  end

  @impl true
  def handle_call({:put, field, value}, _from, state) do
    {:reply, :ok, put_in(state, [:data, field], value)}
  end

  @impl true
  def handle_call(:get_data, _from, state) do
    {:reply, state.data, state}
  end

  @impl true
  def terminate(reason, %{on_terminate: callback} = state) when is_function(callback, 2) do
    callback.(reason, state.data)
    :ok
  end

  def terminate(_reason, _state), do: :ok
end
