defmodule GoodBaseWeb.Admin.CachesLive do
  @moduledoc """
  Superadmin cache inspector and clearing console (`/admin/caches`).

  Lists every cache registered in `GoodBase.Caches.Catalog` on the current BEAM
  node, with live memory and hit-rate metrics, namespace breakdowns, a
  searchable entry browser with sanitized value inspection (for inspectable
  caches), and cluster-wide clear, eviction, and reload actions.
  """
  use GoodBaseWeb, :live_view

  alias GoodBase.Caches
  alias GoodBaseWeb.Format
  alias Phoenix.LiveView.JS

  @page_size 50

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     assign(socket,
       page_title: "Caches",
       summaries: [],
       active_cache_id: nil,
       snapshot: nil,
       namespace: "",
       query: "",
       limit: @page_size,
       entries: [],
       entry_map: %{},
       total_matched: 0,
       entries_truncated?: false,
       inspected_entry: nil,
       confirm_action: nil
     )}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    namespace = parse_string(params["namespace"])
    query = parse_string(params["q"])

    if filter_only_patch?(params["cache"], socket) do
      socket =
        socket
        |> assign(
          namespace: namespace,
          query: query,
          limit: @page_size,
          inspected_entry: nil,
          confirm_action: nil
        )
        |> load_entries()

      {:noreply, socket}
    else
      case Caches.list_summaries(socket.assigns.current_scope) do
        {:ok, summaries} ->
          cache_id = resolve_cache_id(params["cache"], summaries)

          socket =
            socket
            |> assign(
              summaries: summaries,
              active_cache_id: cache_id,
              namespace: namespace,
              query: query,
              limit: @page_size,
              inspected_entry: nil,
              confirm_action: nil
            )
            |> load_active_cache()

          {:noreply, socket}

        {:error, :unauthorized} ->
          {:noreply, handle_unauthorized(socket)}
      end
    end
  end

  @impl true
  def handle_event("refresh", _params, socket) do
    case Caches.list_summaries(socket.assigns.current_scope) do
      {:ok, summaries} ->
        {:noreply,
         socket
         |> assign(summaries: summaries, inspected_entry: nil, confirm_action: nil)
         |> load_active_cache()}

      {:error, :unauthorized} ->
        {:noreply, handle_unauthorized(socket)}
    end
  end

  def handle_event("filter", params, socket) do
    namespace = parse_string(params["namespace"])
    query = parse_string(params["q"])

    {:noreply,
     push_patch(socket,
       to: caches_path(socket.assigns.active_cache_id, namespace: namespace, query: query)
     )}
  end

  def handle_event("clear_filters", _params, socket) do
    {:noreply, push_patch(socket, to: caches_path(socket.assigns.active_cache_id))}
  end

  def handle_event("load_more", _params, socket) do
    next_limit = min(socket.assigns.limit + @page_size, Caches.max_entries_limit())

    {:noreply,
     socket
     |> assign(:limit, next_limit)
     |> load_entries()}
  end

  def handle_event("inspect_entry", %{"id" => entry_id}, socket) when is_binary(entry_id) do
    with cache_id when is_binary(cache_id) <- socket.assigns.active_cache_id,
         {:ok, key} <- Map.fetch(socket.assigns.entry_map, entry_id),
         {:ok, detail} <- Caches.inspect_entry(socket.assigns.current_scope, cache_id, key) do
      {:noreply, assign(socket, :inspected_entry, detail)}
    else
      {:error, :unauthorized} ->
        {:noreply, handle_unauthorized(socket)}

      {:error, :not_found} ->
        {:noreply,
         socket
         |> assign(:inspected_entry, nil)
         |> load_active_cache()
         |> put_flash(:info, "Entry has expired or was already removed.")}

      _other ->
        {:noreply, socket}
    end
  end

  def handle_event("close_inspect", _params, %{assigns: %{confirm_action: action}} = socket)
      when not is_nil(action) do
    {:noreply, socket}
  end

  def handle_event("close_inspect", _params, socket) do
    {:noreply, assign(socket, :inspected_entry, nil)}
  end

  def handle_event("ask_flush", _params, socket) do
    case socket.assigns.snapshot do
      %{spec: spec, running?: true} when spec.clearable? ->
        {:noreply, assign(socket, :confirm_action, {:flush, spec.id, spec.name})}

      _other ->
        {:noreply, socket}
    end
  end

  def handle_event("ask_clear_namespace", %{"namespace" => ns_id}, socket)
      when is_binary(ns_id) do
    with %{spec: spec, running?: true, namespaces: namespaces} when spec.clearable? <-
           socket.assigns.snapshot,
         %{label: label} <- Enum.find(namespaces, &(&1.id == ns_id)) do
      {:noreply, assign(socket, :confirm_action, {:clear_namespace, spec.id, ns_id, label})}
    else
      _other -> {:noreply, socket}
    end
  end

  def handle_event("ask_delete_entry", %{"id" => entry_id}, socket) when is_binary(entry_id) do
    with %{spec: spec, running?: true} when spec.clearable? and spec.inspectable? <-
           socket.assigns.snapshot,
         %{key_display: key_display} <- Enum.find(socket.assigns.entries, &(&1.id == entry_id)) do
      {:noreply, assign(socket, :confirm_action, {:delete_entry, spec.id, entry_id, key_display})}
    else
      _other -> {:noreply, socket}
    end
  end

  def handle_event("cancel_confirm", _params, socket) do
    {:noreply, assign(socket, :confirm_action, nil)}
  end

  def handle_event("confirm_flush", _params, socket) do
    cache_id = socket.assigns.active_cache_id
    scope_phrase = mutation_scope_phrase(socket.assigns.snapshot)
    socket = assign(socket, confirm_action: nil, inspected_entry: nil)

    case Caches.flush_cache(socket.assigns.current_scope, cache_id) do
      {:ok, count} ->
        {:noreply,
         socket
         |> reload_summaries_and_active()
         |> put_flash(:info, "Flushed #{count_label(count, "entry")} #{scope_phrase}.")}

      {:error, :unauthorized} ->
        {:noreply, handle_unauthorized(socket)}

      {:error, _reason} ->
        {:noreply, put_flash(socket, :error, "Could not flush this cache.")}
    end
  end

  def handle_event("confirm_clear_namespace", %{"namespace" => ns_id}, socket)
      when is_binary(ns_id) do
    cache_id = socket.assigns.active_cache_id
    scope_phrase = mutation_scope_phrase(socket.assigns.snapshot)
    socket = assign(socket, confirm_action: nil, inspected_entry: nil)

    case Caches.clear_namespace(socket.assigns.current_scope, cache_id, ns_id) do
      {:ok, count} ->
        {:noreply,
         socket
         |> reload_summaries_and_active()
         |> put_flash(:info, "Cleared #{count_label(count, "entry")} #{scope_phrase}.")}

      {:error, :unauthorized} ->
        {:noreply, handle_unauthorized(socket)}

      {:error, _reason} ->
        {:noreply, put_flash(socket, :error, "Could not clear this namespace.")}
    end
  end

  def handle_event("confirm_delete_entry", %{"id" => entry_id}, socket)
      when is_binary(entry_id) do
    cache_id = socket.assigns.active_cache_id
    scope_phrase = mutation_scope_phrase(socket.assigns.snapshot)
    inspected = socket.assigns.inspected_entry

    socket =
      socket
      |> assign(:confirm_action, nil)
      |> assign(
        :inspected_entry,
        if(inspected && inspected.id == entry_id, do: nil, else: inspected)
      )

    with {:ok, key} <- Map.fetch(socket.assigns.entry_map, entry_id),
         :ok <- Caches.delete_entry(socket.assigns.current_scope, cache_id, key) do
      {:noreply,
       socket
       |> reload_summaries_and_active()
       |> put_flash(:info, "Entry evicted #{scope_phrase}.")}
    else
      {:error, :unauthorized} ->
        {:noreply, handle_unauthorized(socket)}

      _other ->
        {:noreply,
         socket
         |> load_active_cache()
         |> put_flash(:error, "Could not evict that entry.")}
    end
  end

  def handle_event("reload_cache", _params, socket) do
    cache_id = socket.assigns.active_cache_id

    case Caches.reload_cache(socket.assigns.current_scope, cache_id) do
      :ok ->
        {:noreply,
         socket
         |> reload_summaries_and_active()
         |> put_flash(:info, "Reloaded from database across all nodes.")}

      {:error, :unauthorized} ->
        {:noreply, handle_unauthorized(socket)}

      {:error, _reason} ->
        {:noreply, put_flash(socket, :error, "Could not reload this cache.")}
    end
  end

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  defp filter_only_patch?(cache_param, %{
         assigns: %{
           snapshot: %{entries_supported?: true},
           active_cache_id: active_id,
           summaries: summaries
         }
       })
       when is_binary(active_id) do
    resolve_cache_id(cache_param, summaries) == active_id
  end

  defp filter_only_patch?(_cache_param, _socket), do: false

  defp reload_summaries_and_active(socket) do
    case Caches.list_summaries(socket.assigns.current_scope) do
      {:ok, summaries} ->
        socket
        |> assign(:summaries, summaries)
        |> load_active_cache()

      {:error, :unauthorized} ->
        handle_unauthorized(socket)
    end
  end

  defp load_active_cache(%{assigns: %{active_cache_id: nil}} = socket) do
    assign(socket,
      snapshot: nil,
      entries: [],
      entry_map: %{},
      total_matched: 0,
      entries_truncated?: false
    )
  end

  defp load_active_cache(socket) do
    case Caches.inspect_cache(socket.assigns.current_scope, socket.assigns.active_cache_id) do
      {:ok, snapshot} ->
        socket
        |> assign(:snapshot, snapshot)
        |> load_entries()

      {:error, :unauthorized} ->
        handle_unauthorized(socket)

      {:error, :not_found} ->
        assign(socket,
          snapshot: nil,
          entries: [],
          entry_map: %{},
          total_matched: 0,
          entries_truncated?: false
        )
    end
  end

  defp load_entries(%{assigns: %{snapshot: %{entries_supported?: true} = snapshot}} = socket) do
    opts = [
      namespace: socket.assigns.namespace,
      query: socket.assigns.query,
      limit: socket.assigns.limit
    ]

    case Caches.list_entries(socket.assigns.current_scope, snapshot.spec, opts) do
      {:ok, %{entries: entries, total_matched: total, scan_truncated?: truncated?}} ->
        entry_map = Map.new(entries, &{&1.id, &1.key})

        assign(socket,
          entries: entries,
          entry_map: entry_map,
          total_matched: total,
          entries_truncated?: truncated?
        )

      {:error, :unauthorized} ->
        handle_unauthorized(socket)

      {:error, _reason} ->
        assign(socket, entries: [], entry_map: %{}, total_matched: 0, entries_truncated?: false)
    end
  end

  defp load_entries(socket) do
    assign(socket, entries: [], entry_map: %{}, total_matched: 0, entries_truncated?: false)
  end

  defp handle_unauthorized(socket) do
    socket
    |> put_flash(:error, "Superadmin access required.")
    |> push_navigate(to: ~p"/")
  end

  defp resolve_cache_id(id, summaries) when is_binary(id) do
    if Enum.any?(summaries, &(&1.id == id)), do: id, else: first_cache_id(summaries)
  end

  defp resolve_cache_id(_other, summaries), do: first_cache_id(summaries)

  defp first_cache_id([first | _]), do: first.id
  defp first_cache_id([]), do: nil

  defp parse_string(val) when is_binary(val), do: val
  defp parse_string(_other), do: ""

  defp caches_path(cache_id, opts \\ []) do
    params =
      [{"cache", cache_id}, {"namespace", opts[:namespace]}, {"q", opts[:query]}]
      |> Enum.reject(fn {_k, v} -> v in [nil, ""] end)

    case params do
      [] -> ~p"/admin/caches"
      pairs -> "/admin/caches?" <> URI.encode_query(pairs)
    end
  end

  defp namespace_options(namespaces, active_namespace) do
    base = Enum.map(namespaces, &{"#{&1.label} (#{&1.count})", &1.id})

    options =
      if active_namespace != "" and not Enum.any?(namespaces, &(&1.id == active_namespace)) do
        fallback_label =
          if active_namespace == "other", do: "Other (0)", else: "#{active_namespace} (0)"

        base ++ [{fallback_label, active_namespace}]
      else
        base
      end

    [{"All namespaces", ""} | options]
  end

  defp flush_disabled?(snapshot) do
    not snapshot.running? or snapshot.bypass? or
      ((snapshot.entry_count || 0) == 0 and
         not (snapshot.cluster_wide? and snapshot.cluster_size > 1))
  end

  defp namespace_clear_disabled?(snapshot, ns) do
    not snapshot.running? or snapshot.bypass? or
      (ns.count == 0 and not snapshot.scan_truncated? and
         not (snapshot.cluster_wide? and snapshot.cluster_size > 1))
  end

  defp mutation_scope_phrase(%{cluster_wide?: true}), do: "across all nodes"
  defp mutation_scope_phrase(_snapshot), do: "on this node"

  defp confirm_scope_phrase(%{cluster_wide?: true}), do: "across all connected nodes"
  defp confirm_scope_phrase(_snapshot), do: "on this node"

  defp format_count(nil), do: "—"
  defp format_count(n) when is_integer(n) and n < 1_000, do: Integer.to_string(n)

  defp format_count(n) when is_integer(n) do
    n
    |> Integer.to_string()
    |> String.graphemes()
    |> Enum.reverse()
    |> Enum.chunk_every(3)
    |> Enum.map_join(",", &Enum.join/1)
    |> String.reverse()
  end

  defp format_ttl(:infinity, _kind), do: "No expiry"
  defp format_ttl(nil, :settings), do: "Until reload"
  defp format_ttl(nil, _kind), do: "—"
  defp format_ttl(ms, _kind) when ms <= 0, do: "Expired"
  defp format_ttl(ms, _kind) when ms < 1_000, do: "#{ms}ms"

  defp format_ttl(ms, _kind) do
    total_seconds = div(ms, 1_000)
    hours = div(total_seconds, 3_600)
    minutes = div(rem(total_seconds, 3_600), 60)
    seconds = rem(total_seconds, 60)

    cond do
      hours > 0 -> "#{hours}h #{minutes}m"
      minutes > 0 -> "#{minutes}m #{seconds}s"
      true -> "#{seconds}s"
    end
  end

  defp format_reload_interval(ms) when is_integer(ms) and ms > 0 and rem(ms, 60_000) == 0,
    do: "Every #{div(ms, 60_000)}m"

  defp format_reload_interval(ms) when is_integer(ms) and ms > 0 and rem(ms, 1_000) == 0,
    do: "Every #{div(ms, 1_000)}s"

  defp format_reload_interval(ms) when is_integer(ms) and ms > 0, do: "Every #{ms}ms"
  defp format_reload_interval(_disabled), do: "Disabled"

  defp count_label(1, "entry"), do: "1 entry"
  defp count_label(n, "entry"), do: "#{format_count(n)} entries"

  defp cache_status_badge(%{running?: false}), do: {"error", "Stopped"}
  defp cache_status_badge(%{bypass?: true}), do: {"neutral", "Bypass"}
  defp cache_status_badge(%{enabled?: false}), do: {"neutral", "Disabled"}
  defp cache_status_badge(_snapshot), do: {"primary", "Active"}

  defp rail_status_text(%{running?: false}), do: "stopped"
  defp rail_status_text(%{bypass?: true}), do: "bypass"
  defp rail_status_text(%{enabled?: false}), do: "off"
  defp rail_status_text(%{entry_count: count}), do: format_count(count)

  defp filtering?(namespace, query), do: namespace != "" or String.trim(query) != ""

  defp entries_display_capped?(entries, total_matched) do
    total_matched > Caches.max_entries_limit() and
      length(entries) >= Caches.max_entries_limit()
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.admin
      flash={@flash}
      current_scope={@current_scope}
      title="Caches"
      active={:caches}
    >
      <div class="flex flex-wrap items-center justify-between gap-3">
        <p class="text-sm text-muted">
          Inspecting node
          <.tag id="caches-node">{node()}</.tag>
          <span :if={@snapshot && @snapshot.cluster_size > 1}>
            ({@snapshot.cluster_size} nodes connected)
          </span>
          · Clears and reloads propagate across connected nodes for clustered caches.
        </p>
        <div class="flex flex-wrap items-center gap-2">
          <.button
            id="caches-refresh"
            type="button"
            variant="outline"
            size="sm"
            icon="hero-arrow-path-mini"
            phx-click="refresh"
            phx-disable-with="Refreshing..."
          >
            Refresh
          </.button>
          <.button
            :if={@snapshot && @snapshot.spec.settings_path}
            id="caches-settings-link"
            navigate={@snapshot.spec.settings_path}
            variant="outline"
            size="sm"
            icon="hero-adjustments-horizontal-mini"
          >
            Settings
          </.button>
          <.button
            :if={@snapshot && @snapshot.spec.reloadable?}
            id="cache-reload"
            type="button"
            variant="soft"
            size="sm"
            icon="hero-arrow-down-tray-mini"
            phx-click="reload_cache"
            phx-disable-with="Reloading..."
            disabled={not @snapshot.running?}
          >
            Reload from database
          </.button>
          <.button
            :if={@snapshot && @snapshot.spec.clearable?}
            id="cache-flush"
            type="button"
            variant="soft"
            size="sm"
            icon="hero-trash-mini"
            phx-click="ask_flush"
            disabled={flush_disabled?(@snapshot)}
          >
            Flush cache
          </.button>
        </div>
      </div>

      <div class="grid gap-6 lg:grid-cols-[15rem_minmax(0,1fr)] lg:items-start">
        <aside class="space-y-3" aria-label="Registered caches">
          <nav aria-label="Caches">
            <div class="nav-section-header">// Caches</div>
            <div class="flex flex-col gap-0.5">
              <.link
                :for={item <- @summaries}
                id={"cache-nav-#{item.id}"}
                patch={caches_path(item.id)}
                aria-current={item.id == @active_cache_id && "page"}
                class={[
                  "nav-item justify-between",
                  item.id == @active_cache_id && "active"
                ]}
              >
                <span class="truncate">{item.name}</span>
                <span class="shrink-0 font-mono text-[11px] tabular-nums text-muted">
                  {rail_status_text(item)}
                </span>
              </.link>
            </div>
          </nav>
        </aside>

        <div :if={@snapshot} id={"cache-detail-#{@snapshot.spec.id}"} class="min-w-0 space-y-4">
          <.panel id={"cache-overview-#{@snapshot.spec.id}"} title={@snapshot.spec.name}>
            <:actions>
              <% {badge_kind, badge_label} = cache_status_badge(@snapshot) %>
              <.status_badge id="cache-status-badge" kind={badge_kind} dot>
                {badge_label}
              </.status_badge>
            </:actions>

            <div class="space-y-4">
              <p :if={@snapshot.spec.description} class="text-sm text-muted">
                {@snapshot.spec.description}
              </p>

              <.notice :if={not @snapshot.running?} id="cache-stopped-notice" kind="error">
                <:title>Cache unavailable</:title>
                The cache process is not running on this node.
              </.notice>

              <.notice :if={@snapshot.bypass?} id="cache-bypass-notice" kind="warning">
                <:title>Bypass mode active</:title>
                This cache is running with <.tag>Nebulex.Adapters.Nil</.tag>, so reads and writes
                are not stored.
              </.notice>

              <.notice
                :if={@snapshot.running? and not @snapshot.bypass? and not @snapshot.enabled?}
                id="cache-disabled-notice"
                kind="warning"
              >
                <:title>Read-through caching is disabled</:title>
                The
                <.tag>cache:enabled</.tag>
                setting is off, so lookups query the database directly.
                <:actions>
                  <.button
                    :if={@snapshot.spec.settings_path}
                    navigate={@snapshot.spec.settings_path}
                    variant="outline"
                    size="sm"
                  >
                    Open settings
                  </.button>
                </:actions>
              </.notice>

              <.notice
                :if={not @snapshot.spec.inspectable?}
                id="cache-redacted-notice"
                kind="info"
              >
                <:title>Keys and values hidden</:title>
                Individual entries are hidden because this cache stores credentials and tokens.
                Flushing forces a fresh reload from the database on the next request.
              </.notice>

              <.stats>
                <:stat
                  label="Entries"
                  description={
                    if @snapshot.scan_truncated?,
                      do: "Breakdown sampled from #{format_count(Caches.max_scan_entries())} keys",
                      else: "Stored on this node"
                  }
                >
                  {format_count(@snapshot.entry_count)}
                </:stat>
                <:stat
                  label="Memory"
                  description={
                    if @snapshot.memory_total,
                      do: "of #{Format.bytes(@snapshot.memory_total)} limit",
                      else: "Current ETS allocation"
                  }
                >
                  {Format.bytes(@snapshot.memory_used)}
                </:stat>
                <:stat
                  :if={@snapshot.stats}
                  label="Hit rate"
                  description={"#{format_count(@snapshot.stats.hits)} hits · #{format_count(@snapshot.stats.misses)} misses"}
                >
                  {if @snapshot.stats.hit_rate, do: "#{@snapshot.stats.hit_rate}%", else: "—"}
                </:stat>
                <:stat
                  :if={@snapshot.stats}
                  label="Evictions"
                  description={"#{format_count(@snapshot.stats.expirations)} expired · #{format_count(@snapshot.stats.deletions)} deleted"}
                >
                  {format_count(@snapshot.stats.evictions)}
                </:stat>
                <:stat
                  :if={is_nil(@snapshot.stats) and @snapshot.spec.kind == :settings}
                  label="Auto-reload"
                  description="Database poll interval"
                >
                  {format_reload_interval(@snapshot.reload_ms)}
                </:stat>
              </.stats>

              <.list>
                <:item title="Module">
                  <.tag>{inspect(@snapshot.spec.module)}</.tag>
                </:item>
                <:item title="Adapter">
                  <.tag>{if @snapshot.adapter, do: inspect(@snapshot.adapter), else: "—"}</.tag>
                </:item>
                <:item title="Topology">
                  {@snapshot.topology}
                </:item>
              </.list>
            </div>
          </.panel>

          <.panel
            :if={@snapshot.namespaces != []}
            id="cache-namespaces-panel"
            title="Namespaces"
            icon="hero-squares-2x2"
          >
            <:actions :if={@snapshot.scan_truncated?}>
              <span class="font-mono text-[11px] normal-case tracking-normal text-muted">
                Counts sampled from first {format_count(Caches.max_scan_entries())} keys
              </span>
            </:actions>
            <.table
              id="cache-namespaces"
              rows={@snapshot.namespaces}
              row_id={&"cache-namespace-#{&1.id}"}
            >
              <:col :let={ns} label="Namespace">
                <div class="min-w-0">
                  <div class="font-medium text-base-content">{ns.label}</div>
                  <div :if={ns.description} class="text-xs text-muted">{ns.description}</div>
                </div>
              </:col>
              <:col :let={ns} label={if @snapshot.scan_truncated?, do: "Sampled", else: "Entries"}>
                <span class="font-mono text-xs tabular-nums">{format_count(ns.count)}</span>
              </:col>
              <:action :let={ns}>
                <.button
                  :if={@snapshot.entries_supported?}
                  id={"filter-namespace-#{ns.id}"}
                  patch={caches_path(@snapshot.spec.id, namespace: ns.id, query: @query)}
                  variant="ghost"
                  size="sm"
                  aria-label={"Browse #{ns.label}"}
                >
                  Browse
                </.button>
                <.button
                  :if={ns.clearable?}
                  id={"clear-namespace-#{ns.id}"}
                  type="button"
                  variant="ghost"
                  size="sm"
                  icon="hero-trash-mini"
                  phx-click="ask_clear_namespace"
                  phx-value-namespace={ns.id}
                  disabled={namespace_clear_disabled?(@snapshot, ns)}
                  aria-label={"Clear #{ns.label}"}
                >
                  Clear
                </.button>
              </:action>
            </.table>
          </.panel>

          <.panel
            :if={@snapshot.spec.inspectable?}
            id="cache-entries-panel"
            title="Entries"
            icon="hero-magnifying-glass"
          >
            <:actions>
              <span class="font-mono text-[11px] normal-case tracking-normal tabular-nums text-muted">
                Showing {format_count(length(@entries))} of {format_count(@total_matched)}
              </span>
            </:actions>

            <div class="space-y-4">
              <form
                id="cache-entry-filter-form"
                phx-change="filter"
                phx-submit="filter"
                class="grid gap-3 sm:grid-cols-[minmax(0,1fr)_14rem_auto] sm:items-end"
              >
                <.input
                  id="cache-entry-search"
                  name="q"
                  type="search"
                  label="Search keys"
                  value={@query}
                  placeholder="Filter by key substring"
                  autocomplete="off"
                  phx-debounce="200"
                />
                <.input
                  id="cache-entry-namespace"
                  name="namespace"
                  type="select"
                  label="Namespace"
                  value={@namespace}
                  options={namespace_options(@snapshot.namespaces, @namespace)}
                />
                <div :if={filtering?(@namespace, @query)} class="mb-2">
                  <.button
                    id="cache-clear-filters"
                    type="button"
                    variant="ghost"
                    size="sm"
                    phx-click="clear_filters"
                  >
                    Clear filter
                  </.button>
                </div>
              </form>

              <.notice :if={@entries_truncated?} id="cache-scan-truncated-notice" kind="info">
                Showing results from the first {format_count(Caches.max_scan_entries())} keys on
                this node to keep inspection responsive.
              </.notice>

              <.table
                id="cache-entries"
                rows={@entries}
                row_id={&"cache-entry-#{&1.id}"}
                empty={@entries == []}
              >
                <:empty_state>
                  <.empty_state
                    id="cache-entries-empty"
                    icon="hero-circle-stack"
                    title={
                      if filtering?(@namespace, @query),
                        do: "No matching cache entries",
                        else: "No cached entries on this node"
                    }
                  >
                    <%= if filtering?(@namespace, @query) do %>
                      No entries matched the active filter.
                    <% else %>
                      Entries appear here as the application populates this cache.
                    <% end %>
                    <:actions :if={filtering?(@namespace, @query)}>
                      <.button
                        type="button"
                        variant="outline"
                        size="sm"
                        phx-click="clear_filters"
                      >
                        Reset filters
                      </.button>
                    </:actions>
                  </.empty_state>
                </:empty_state>

                <:col :let={entry} label="Key">
                  <span class="block max-w-md break-all font-mono text-xs text-base-content">
                    {entry.key_display}
                  </span>
                </:col>
                <:col :let={entry} label="Namespace">
                  <.tag>{entry.namespace_label}</.tag>
                </:col>
                <:col :let={entry} label="TTL">
                  <span class="whitespace-nowrap font-mono text-xs tabular-nums text-muted">
                    {format_ttl(entry.ttl_ms, @snapshot.spec.kind)}
                  </span>
                </:col>
                <:action :let={entry}>
                  <.button
                    id={"inspect-entry-#{entry.id}"}
                    type="button"
                    variant="ghost"
                    size="sm"
                    icon="hero-eye-mini"
                    phx-click="inspect_entry"
                    phx-value-id={entry.id}
                    aria-label={"Inspect #{entry.key_display}"}
                  >
                    Inspect
                  </.button>
                  <.button
                    :if={entry.deletable?}
                    id={"evict-entry-#{entry.id}"}
                    type="button"
                    variant="ghost"
                    size="sm"
                    icon="hero-trash-mini"
                    phx-click="ask_delete_entry"
                    phx-value-id={entry.id}
                    aria-label={"Evict #{entry.key_display}"}
                  >
                    Evict
                  </.button>
                </:action>
              </.table>

              <.load_more
                :if={length(@entries) < min(@total_matched, Caches.max_entries_limit())}
                id="cache-entries-load-more"
                phx-click="load_more"
              />

              <p
                :if={entries_display_capped?(@entries, @total_matched)}
                id="cache-entries-limit-notice"
                class="text-center text-xs text-muted"
              >
                Showing the maximum {format_count(Caches.max_entries_limit())} entries. Narrow the
                search or namespace filter to find a specific key.
              </p>
            </div>
          </.panel>
        </div>
      </div>

      <div :if={@inspected_entry} aria-hidden={not is_nil(@confirm_action) && "true"}>
        <.sheet
          id="cache-entry-sheet"
          title="Cache entry"
          on_cancel={if is_nil(@confirm_action), do: "close_inspect"}
        >
          <:description>
            Sanitized snapshot from node <.tag>{node()}</.tag>.
          </:description>

          <div class="space-y-4">
            <div class="flex items-start justify-between gap-2">
              <span class="break-all font-mono text-xs text-base-content">
                {@inspected_entry.key_display}
              </span>
              <.copy_button
                id="copy-cache-entry-key"
                value={@inspected_entry.key_display}
                label="Copy cache key"
              />
            </div>

            <.list>
              <:item title="Namespace">
                <.tag>{@inspected_entry.namespace_label}</.tag>
              </:item>
              <:item title="TTL">
                <span class="font-mono text-xs tabular-nums">
                  {format_ttl(@inspected_entry.ttl_ms, @snapshot.spec.kind)}
                </span>
              </:item>
              <:item title="Size">
                <span class="font-mono text-xs tabular-nums">
                  {Format.bytes(@inspected_entry.size_bytes)}
                </span>
              </:item>
            </.list>

            <.notice :if={@inspected_entry.redacted?} id="cache-entry-redacted-notice" kind="info">
              Sensitive fields were redacted before display.
            </.notice>

            <.code_block id="cache-entry-value" title="Value">
              <:source>{@inspected_entry.value_formatted}</:source>
            </.code_block>
          </div>

          <:footer>
            <.button type="button" variant="ghost" phx-click="close_inspect">Close</.button>
            <.button
              :if={@inspected_entry.deletable?}
              id="sheet-evict-entry"
              type="button"
              variant="soft"
              icon="hero-trash-mini"
              phx-click="ask_delete_entry"
              phx-value-id={@inspected_entry.id}
            >
              Evict entry
            </.button>
          </:footer>
        </.sheet>
      </div>

      <.confirm_dialog
        :if={match?({:flush, _, _}, @confirm_action)}
        id="confirm-flush-cache"
        title="Flush cache"
        confirm_label="Flush cache"
        on_confirm="confirm_flush"
        on_cancel="cancel_confirm"
      >
        <% {:flush, _id, name} = @confirm_action %> This removes every entry in
        <strong>{name}</strong>
        {confirm_scope_phrase(@snapshot)}. Subsequent
        reads will reload from the database or upstream source.
      </.confirm_dialog>

      <.confirm_dialog
        :if={match?({:clear_namespace, _, _, _}, @confirm_action)}
        id="confirm-clear-namespace"
        title="Clear namespace"
        confirm_label="Clear namespace"
        on_confirm={JS.push("confirm_clear_namespace", value: %{namespace: elem(@confirm_action, 2)})}
        on_cancel="cancel_confirm"
      >
        <% {:clear_namespace, _id, _ns_id, ns_label} = @confirm_action %> This clears every cached entry under
        <strong>{ns_label}</strong>
        {confirm_scope_phrase(@snapshot)}.
      </.confirm_dialog>

      <.confirm_dialog
        :if={match?({:delete_entry, _, _, _}, @confirm_action)}
        id="confirm-delete-entry"
        title="Evict entry"
        confirm_label="Evict entry"
        on_confirm={JS.push("confirm_delete_entry", value: %{id: elem(@confirm_action, 2)})}
        on_cancel="cancel_confirm"
      >
        <% {:delete_entry, _id, _entry_id, key_display} = @confirm_action %> This removes
        <code class="tag-badge inline max-w-full break-all">{key_display}</code>
        from the cache {confirm_scope_phrase(@snapshot)}.
      </.confirm_dialog>
    </Layouts.admin>
    """
  end
end
