defmodule GoodBase.Horde.ClusterMonitor do
  @moduledoc """
  Monitors BEAM node membership for logging, telemetry, and defense-in-depth
  node validation.

  Watches `:nodeup` and `:nodedown` via `:net_kernel.monitor_nodes/2`. When
  `:trusted_suffixes` is configured under `config :goodbase, GoodBase.Horde`,
  joining nodes whose name does not match any suffix are logged as warnings and
  disconnected with `Node.disconnect/1`.

  Horde cluster membership itself is managed via `members: :auto` in
  `GoodBase.Horde.Registry` and `GoodBase.Horde.DynamicSupervisor`. Because
  `:nodeup` fires after the Erlang distribution handshake completes, primary
  access control still belongs to the Erlang cookie and network boundary.

  Emits `:telemetry` events with `%{count: 1}` and `%{node: node}`:

    * `[:goodbase, :horde, :node, :up]` - a trusted node joined.
    * `[:goodbase, :horde, :node, :rejected]` - an untrusted node was disconnected.
    * `[:goodbase, :horde, :node, :down]` - a node left the cluster.
  """

  use GenServer

  require Logger

  alias GoodBase.Horde, as: BaseHorde

  @doc "Starts the cluster monitor."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(opts) do
    :net_kernel.monitor_nodes(true, node_type: :visible)
    suffixes = Keyword.get_lazy(opts, :trusted_suffixes, &BaseHorde.trusted_suffixes/0)
    {:ok, %{trusted_suffixes: suffixes}}
  end

  @impl true
  def handle_info({:nodeup, node, _info}, state) do
    if trusted_node?(node, state.trusted_suffixes) do
      Logger.info("GoodBase.Horde.ClusterMonitor: trusted node joined: #{node}")
      :telemetry.execute([:goodbase, :horde, :node, :up], %{count: 1}, %{node: node})
    else
      Logger.warning("GoodBase.Horde.ClusterMonitor: untrusted node rejected: #{node}")
      :telemetry.execute([:goodbase, :horde, :node, :rejected], %{count: 1}, %{node: node})
      Node.disconnect(node)
    end

    {:noreply, state}
  end

  @impl true
  def handle_info({:nodedown, node, _info}, state) do
    Logger.info("GoodBase.Horde.ClusterMonitor: node left: #{node}")
    :telemetry.execute([:goodbase, :horde, :node, :down], %{count: 1}, %{node: node})
    {:noreply, state}
  end

  @impl true
  def handle_info(_msg, state) do
    {:noreply, state}
  end

  @doc """
  Returns whether `node` matches at least one suffix in `trusted_suffixes`.

  An empty suffix list trusts all nodes.
  """
  @spec trusted_node?(node(), [String.t()]) :: boolean()
  def trusted_node?(_node, []), do: true

  def trusted_node?(node, suffixes) when is_atom(node) and is_list(suffixes) do
    node_str = Atom.to_string(node)
    Enum.any?(suffixes, &String.ends_with?(node_str, &1))
  end
end
