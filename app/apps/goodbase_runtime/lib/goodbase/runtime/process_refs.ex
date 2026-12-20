defmodule GoodBase.Runtime.ProcessRefs do
  @moduledoc """
  One generation's monitored local process handles. The owner and identity
  must restart together. A resolved PID is a point-in-time observation only.
  """

  use GenServer

  alias GoodBase.Runtime.Contract.Fields
  alias GoodBase.Runtime.Identity

  @capacity 4096

  @doc "Starts after Identity. Tests may supply a name, identity callback and smaller limit."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc "Issues or reuses an opaque handle for an already known live local process."
  @spec identify(term(), GenServer.server()) :: {:ok, String.t()} | {:error, atom()}
  def identify(pid, server \\ __MODULE__)

  def identify(pid, server) when is_pid(pid) and node(pid) == node(),
    do: call(server, {:identify, pid})

  def identify(_, _), do: {:error, :invalid_request}

  @doc "Resolves a handle for a trusted, authorized local inspection context."
  @spec resolve(map(), term(), GenServer.server()) :: {:ok, pid()} | {:error, atom()}
  def resolve(ctx, id, server \\ __MODULE__)

  def resolve(
        %{profile: :dev_local, grants: %MapSet{} = grants, identity: %{runtime_id: runtime}},
        id,
        server
      ) do
    cond do
      not MapSet.member?(grants, "inspection.v1") -> {:error, :access_denied}
      not Fields.id?(:process, id) -> {:error, :invalid_request}
      true -> call(server, {:resolve, runtime, id})
    end
  end

  def resolve(_, _, _), do: {:error, :access_denied}

  defp call(server, request) do
    GenServer.call(server, request, 1000)
  catch
    :exit, {:timeout, _} -> {:error, :timeout}
    :exit, _ -> {:error, :disabled}
  end

  @impl true
  def init(opts) do
    identity = Keyword.get(opts, :identity, Function.capture(Identity, :current, 0))
    limit = Keyword.get(opts, :limit, @capacity)

    with {:ok, %{runtime_id: runtime}} <- read_identity(identity),
         true <- Fields.id?(:runtime, runtime) and limit in 1..@capacity do
      {:ok, %{runtime: runtime, identity: identity, limit: limit, by_pid: %{}, by_id: %{}}}
    else
      _ -> {:stop, :disabled}
    end
  end

  @impl true
  def handle_call({:identify, pid}, _, state) do
    with :ok <- current(state, state.runtime) do
      identify_live(state, pid)
    else
      error -> {:reply, error, state}
    end
  end

  def handle_call({:resolve, runtime, id}, _, state) do
    with :ok <- current(state, runtime),
         {:ok, pid} <- Map.fetch(state.by_id, id) do
      if Process.alive?(pid), do: {:reply, {:ok, pid}, state}, else: gone(state, pid)
    else
      :error -> {:reply, {:error, :process_gone}, state}
      error -> {:reply, error, state}
    end
  end

  @impl true
  def handle_info({:DOWN, ref, :process, pid, _}, state) do
    case state.by_pid do
      %{^pid => {_, ^ref}} -> {:noreply, remove(state, pid)}
      _ -> {:noreply, state}
    end
  end

  def handle_info(_, state), do: {:noreply, state}

  defp read_identity(identity) do
    identity.()
  catch
    _, _ -> {:error, :disabled}
  end

  defp current(%{runtime: runtime, identity: identity}, runtime) do
    case read_identity(identity) do
      {:ok, %{runtime_id: ^runtime}} -> :ok
      {:ok, _} -> {:error, :stale_instance}
      {:error, :disabled} -> {:error, :disabled}
    end
  end

  defp current(_, _), do: {:error, :stale_instance}

  defp identify_live(state, pid) do
    cond do
      not Process.alive?(pid) -> gone(state, pid)
      is_map_key(state.by_pid, pid) -> {:reply, {:ok, elem(state.by_pid[pid], 0)}, state}
      map_size(state.by_pid) >= state.limit -> {:reply, {:error, :reference_limit}, state}
      true -> issue(state, pid)
    end
  end

  defp issue(state, pid) do
    id = new_id(state.by_id)
    ref = Process.monitor(pid)
    by_pid = Map.put(state.by_pid, pid, {id, ref})
    by_id = Map.put(state.by_id, id, pid)
    next = %{state | by_pid: by_pid, by_id: by_id}

    if Process.alive?(pid), do: {:reply, {:ok, id}, next}, else: gone(next, pid)
  end

  defp new_id(by_id) do
    id = "pr_" <> Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)
    if Map.has_key?(by_id, id), do: new_id(by_id), else: id
  end

  defp gone(state, pid) do
    case state.by_pid do
      %{^pid => {_, ref}} ->
        Process.demonitor(ref, [:flush])
        {:reply, {:error, :process_gone}, remove(state, pid)}

      _ ->
        {:reply, {:error, :process_gone}, state}
    end
  end

  defp remove(state, pid) do
    {{id, _}, by_pid} = Map.pop!(state.by_pid, pid)
    %{state | by_pid: by_pid, by_id: Map.delete(state.by_id, id)}
  end
end
