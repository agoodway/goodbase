defmodule GoodBaseWeb.Admin.ClusterLive do
  @moduledoc "Read-only view of boot selections and live workload providers."
  use GoodBaseWeb, :live_view

  alias GoodBase.Workloads

  @impl true
  def mount(_params, _session, socket) do
    socket = assign(socket, page_title: "Cluster", selections: %{}, providers: nil)

    if connected?(socket) do
      :ok = :net_kernel.monitor_nodes(true)
      {:ok, socket |> refresh_nodes() |> subscribe()}
    else
      {:ok, socket}
    end
  end

  @impl true
  def handle_info({event, _node}, socket) when event in [:nodeup, :nodedown] do
    {:noreply, refresh_nodes(socket)}
  end

  def handle_info({ref, event, key, pids}, %{assigns: %{subscription: ref}} = socket)
      when event in [:join, :leave] do
    providers = socket.assigns.providers
    current = Map.get(providers, key, [])

    members =
      case event do
        :join -> pids ++ current
        :leave -> current -- pids
      end

    updated =
      if members == [], do: Map.delete(providers, key), else: Map.put(providers, key, members)

    {:noreply, assign(socket, :providers, updated)}
  end

  def handle_info({:DOWN, ref, :process, _, _}, %{assigns: %{scope_monitor: ref}} = socket) do
    {:noreply, retry(socket)}
  end

  def handle_info(:resubscribe, socket), do: {:noreply, subscribe(socket)}
  def handle_info(_, socket), do: {:noreply, socket}

  defp refresh_nodes(socket) do
    selections = Workloads.selected_by_node(Map.keys(socket.assigns.selections))
    assign(socket, selections: selections, connected_nodes: Node.list())
  end

  defp subscribe(socket) do
    # The subscription ref tracks membership, not the lifetime of the scope.
    monitor = Process.monitor(Workloads.Discovery)

    try do
      {ref, snapshot} = Workloads.subscribe()
      assign(socket, scope_monitor: monitor, subscription: ref, providers: snapshot)
    catch
      :exit, {_, {:gen_server, :call, [Workloads.Discovery | _]}} ->
        Process.demonitor(monitor, [:flush])
        retry(socket)
    end
  end

  defp retry(socket) do
    Process.send_after(self(), :resubscribe, 1_000)
    assign(socket, scope_monitor: nil, subscription: nil, providers: nil)
  end

  defp provider_rows(providers) do
    for {key, pids} <- providers,
        {host, count} <- Enum.frequencies_by(pids, &node/1) do
      {label(key), host, count}
    end
    |> Enum.sort()
  end

  defp label({app, name}), do: "#{app}:#{name}"
  defp label(app), do: Atom.to_string(app)

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.admin flash={@flash} current_scope={@current_scope} title="Cluster" active={:cluster}>
      <div :if={@selections == %{}} role="status"><.spinner /> Loading cluster</div>
      <div :if={@selections != %{}} class="space-y-6">
        <.table id="cluster-nodes" rows={Enum.sort(@selections)}>
          <:col :let={{host, _}} label="Node"><code class="break-all">{host}</code></:col>
          <:col :let={{host, _}} label="Connection">
            <%= cond do %>
              <% host == node() -> %>
                <.status_badge kind="primary" dot>Local</.status_badge>
              <% host in @connected_nodes -> %>
                <.status_badge kind="primary" dot>Connected</.status_badge>
              <% true -> %>
                <.status_badge>Disconnected</.status_badge>
            <% end %>
          </:col>
          <:col :let={{_, keys}} label="Selected at boot">
            <%= cond do %>
              <% keys == :unknown -> %>
                Unknown
              <% MapSet.size(keys) == 0 -> %>
                None
              <% true -> %>
                <div class="space-y-1">
                  <code :for={key <- Enum.sort(keys)} class="block break-all">{label(key)}</code>
                </div>
            <% end %>
          </:col>
        </.table>
        <section aria-labelledby="providers-title" class="space-y-3">
          <div>
            <h2 id="providers-title" class="font-semibold">Live providers</h2>
            <p class="text-sm text-muted">
              Only processes advertising a workload appear here. Boot selection alone does not indicate readiness.
            </p>
          </div>
          <.notice :if={is_nil(@providers)} id="discovery-unavailable" kind="warning" role="status">
            Provider discovery is unavailable. Retrying automatically.
          </.notice>
          <.table
            :if={@providers}
            id="cluster-providers"
            rows={provider_rows(@providers)}
            empty={@providers == %{}}
          >
            <:col :let={{key, _, _}} label="Workload"><code class="break-all">{key}</code></:col>
            <:col :let={{_, host, _}} label="Node"><code class="break-all">{host}</code></:col>
            <:col :let={{_, _, count}} label="Providers">{count}</:col>
            <:empty_state>
              <.empty_state id="no-providers" title="No providers visible">
                Providers appear automatically when they register.
              </.empty_state>
            </:empty_state>
          </.table>
        </section>
      </div>
    </Layouts.admin>
    """
  end
end
