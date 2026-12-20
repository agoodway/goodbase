defmodule GoodBase.Runtime.Local.Listener do
  @moduledoc """
  One unnamed listener per generation. The trusted identity callback supplies
  the binding at startup. The dispatcher owns authorization, operation schemas,
  shared inspection admission and the generation check at release.
  """

  use GenServer

  alias GoodBase.Runtime.Local.Connection
  alias GoodBase.Runtime.Local.Endpoint

  @slots 4

  @doc "Start with :identity (arity zero) and :dispatch_local (arity one)."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    identity = Keyword.fetch!(opts, :identity)
    dispatch = Keyword.fetch!(opts, :dispatch_local)

    with true <- is_function(dispatch, 1),
         {:ok, binding} <- identity.(),
         {:ok, endpoint} <- Endpoint.open(binding) do
      send(self(), :accept)
      {:ok, %{endpoint: endpoint, identity: binding, dispatch: dispatch, clients: MapSet.new()}}
    else
      _ -> {:error, :unsafe_endpoint}
    end
  catch
    _, _ -> {:error, :unsafe_endpoint}
  end

  @impl true
  def handle_info(:accept, state) do
    case :socket.accept(state.endpoint.socket, :nowait) do
      {:ok, client} ->
        state = admit(client, state)
        send(self(), :accept)
        {:noreply, state}

      {:select, _} ->
        {:noreply, state}

      {:error, :econnaborted} ->
        send(self(), :accept)
        {:noreply, state}

      {:error, _} ->
        {:stop, :listener_failed, state}
    end
  end

  def handle_info({:"$socket", _, :select, _}, state), do: handle_info(:accept, state)
  def handle_info({:"$socket", _, :abort, _}, state), do: {:stop, :listener_failed, state}

  def handle_info({:EXIT, pid, _}, state) do
    {:noreply, %{state | clients: MapSet.delete(state.clients, pid)}}
  end

  def handle_info(_, state), do: {:noreply, state}

  defp admit(client, state) do
    if MapSet.size(state.clients) < @slots do
      pid = Connection.start_link(client, state.identity, state.dispatch)
      %{state | clients: MapSet.put(state.clients, pid)}
    else
      Connection.reject(client, state.identity)
      state
    end
  end

  @impl true
  def format_status(status) do
    Map.merge(status, %{state: :redacted, message: :redacted, reason: :redacted, log: []})
  end

  @impl true
  def terminate(_, state) do
    Enum.each(state.clients, &Process.exit(&1, :kill))
    Endpoint.close(state.endpoint)
  end
end
