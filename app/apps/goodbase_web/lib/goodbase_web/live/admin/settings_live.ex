defmodule GoodBaseWeb.Admin.SettingsLive do
  @moduledoc """
  The installation's settings (`GoodBase.Settings`), arranged as a two-pane
  operator console: a source index with cross-source search and origin filters
  beside a focused panel for the active source.

  Each source saves on its own. A value equal to the setting's configured value
  or default stores no override, and deletes one that exists. A setting the
  environment sets is shown read-only, naming its variable.
  """
  use GoodBaseWeb, :live_view

  alias GoodBase.{Settings, Storage}
  alias GoodBase.Settings.{Catalog, Setting}
  alias Phoenix.LiveView.JS

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(
       page_title: "Settings",
       active_section: nil,
       filter: :all,
       query: "",
       drafts: %{},
       failed: %{}
     )
     |> load()}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    {:noreply,
     socket
     |> assign(
       active_section: resolve_section(params["section"], socket.assigns.sources),
       filter: parse_filter(params["filter"]),
       query: parse_query(params["q"])
     )
     |> assign_view()}
  end

  defp resolve_section(key, sources) when is_binary(key) do
    if Enum.any?(sources, &(&1.key == key)), do: key, else: first_source_key(sources)
  end

  defp resolve_section(_other, sources), do: first_source_key(sources)

  defp first_source_key([first | _]), do: first.key
  defp first_source_key([]), do: nil

  defp parse_filter("overridden"), do: :overridden
  defp parse_filter("locked"), do: :locked
  defp parse_filter(_other), do: :all

  defp parse_query(q) when is_binary(q), do: q
  defp parse_query(_other), do: ""

  defp load(socket) do
    sources =
      for {source, settings} <- Catalog.grouped() do
        build_source(source, settings, socket.assigns.drafts, socket.assigns.failed)
      end

    totals = %{
      all: Enum.sum(Enum.map(sources, &length(&1.settings))),
      overridden: Enum.sum(Enum.map(sources, & &1.overridden_count)),
      locked: Enum.sum(Enum.map(sources, & &1.locked_count))
    }

    socket
    |> assign(sources: sources, totals: totals)
    |> assign_view()
  end

  @doc "Storage connection test action for the admin settings header."
  @spec storage_action(map()) :: Phoenix.LiveView.Rendered.t()
  def storage_action(assigns) do
    ~H"""
    <.button
      id="settings-test-storage"
      type="button"
      variant="outline"
      size="sm"
      phx-click="test_storage"
      phx-disable-with="Testing..."
    >
      Test connection
    </.button>
    """
  end

  defp header_action(%{source: %{action: {module, function}}} = assigns) do
    apply(module, function, [assigns])
  end

  defp saved_value(setting) do
    cond do
      Setting.redacted?(setting) -> ""
      setting.type == :json -> Jason.encode!(Settings.value(setting))
      true -> to_string(Settings.value(setting))
    end
  end

  defp build_source(source, settings, drafts, failed) do
    key = source.key()
    {failed_submitted, errors, source_error} = Map.get(failed, key, {%{}, [], nil})
    draft = Map.get(drafts, key, %{})

    saved_params = Map.new(settings, fn s -> {name(s), saved_value(s)} end)
    origins = Map.new(settings, &{&1.key, Settings.origin(&1)})

    base_values =
      Map.new(
        settings,
        &{&1.key, if(Setting.redacted?(&1), do: "[REDACTED]", else: Settings.base_value(&1))}
      )

    params =
      Map.new(settings, fn s ->
        field_name = name(s)

        value =
          resolve_field_value(
            origins[s.key],
            field_name,
            saved_params,
            failed_submitted,
            draft
          )

        {field_name, value}
      end)

    dirty_count =
      Enum.count(settings, fn s ->
        origins[s.key] != :env and params[name(s)] != saved_params[name(s)]
      end)

    overridden_count = Enum.count(Map.values(origins), &(&1 == :override))
    locked_count = Enum.count(Map.values(origins), &(&1 == :env))

    %{
      key: key,
      name: source.name(),
      action:
        if(function_exported?(source, :header_action_component, 0),
          do: source.header_action_component()
        ),
      description: source_description(source),
      settings: settings,
      origins: origins,
      base_values: base_values,
      saved_params: saved_params,
      overridden_count: overridden_count,
      locked_count: locked_count,
      all_locked?: settings != [] and locked_count == length(settings),
      dirty_count: dirty_count,
      source_error: source_error,
      # `config :phoenix, :filter_parameters` names `setting_values`, which keeps
      # the submitted values out of the logs.
      form: to_form(params, as: :setting_values, id: key, errors: errors)
    }
  end

  defp resolve_field_value(:env, field_name, saved_params, _failed, _draft),
    do: saved_params[field_name]

  defp resolve_field_value(_origin, field_name, saved_params, failed_submitted, draft) do
    cond do
      Map.has_key?(failed_submitted, field_name) -> failed_submitted[field_name]
      Map.has_key?(draft, field_name) -> draft[field_name]
      true -> saved_params[field_name]
    end
  end

  defp assign_view(socket) do
    %{sources: sources, active_section: active_section, filter: filter, query: query} =
      socket.assigns

    trimmed_query = String.trim(query)
    filtering? = trimmed_query != "" or filter != :all

    visible_sources =
      if filtering? do
        sources
        |> Enum.map(fn source ->
          matched =
            Enum.filter(source.settings, &matches_setting?(source, &1, filter, trimmed_query))

          %{source | settings: matched}
        end)
        |> Enum.reject(&(&1.settings == []))
      else
        case Enum.find(sources, &(&1.key == active_section)) do
          nil -> Enum.take(sources, 1)
          source -> [source]
        end
      end

    visible_count = Enum.sum(Enum.map(visible_sources, &length(&1.settings)))
    active_source = Enum.find(sources, &(&1.key == active_section))

    assign(socket,
      filtering?: filtering?,
      visible_sources: visible_sources,
      visible_count: visible_count,
      active_source: active_source
    )
  end

  defp matches_setting?(source, setting, filter, query) do
    origin_matches? =
      case filter do
        :all -> true
        :overridden -> source.origins[setting.key] == :override
        :locked -> source.origins[setting.key] == :env
      end

    query_matches? =
      if query == "" do
        true
      else
        needle = String.downcase(query)

        [source.name, setting.group, setting.label, setting.description, setting.key, setting.env]
        |> Enum.reject(&is_nil/1)
        |> Enum.any?(&String.contains?(String.downcase(&1), needle))
      end

    origin_matches? and query_matches?
  end

  defp source_description(source) do
    if function_exported?(source, :description, 0), do: source.description(), else: nil
  end

  defp name(%Setting{key: key}), do: key |> String.split(":", parts: 2) |> List.last()

  @impl true
  def handle_event("search", %{"q" => q}, socket) when is_binary(q) do
    {:noreply, socket |> assign(:query, q) |> assign_view()}
  end

  def handle_event("clear_search", _params, socket) do
    {:noreply, socket |> assign(:query, "") |> assign_view()}
  end

  def handle_event("clear_filters", _params, socket) do
    {:noreply, push_patch(socket, to: settings_path(section: socket.assigns.active_section))}
  end

  def handle_event("set_filter", %{"filter" => filter}, socket)
      when filter in ["all", "overridden", "locked"] do
    params =
      [
        section: socket.assigns.active_section,
        filter: if(filter == "all", do: nil, else: filter),
        q: blank_to_nil(socket.assigns.query)
      ]

    {:noreply, push_patch(socket, to: settings_path(params))}
  end

  def handle_event("change", %{"source" => source_key} = params, socket) do
    submitted = Map.get(params, "setting_values")

    case {Enum.find(socket.assigns.sources, &(&1.key == source_key)), submitted} do
      {source, %{} = submitted} when not is_nil(source) ->
        {:noreply, apply_draft(socket, source, submitted)}

      _other ->
        {:noreply, socket}
    end
  end

  def handle_event("discard", %{"source" => source_key}, socket) when is_binary(source_key) do
    drafts = Map.delete(socket.assigns.drafts, source_key)
    failed = Map.delete(socket.assigns.failed, source_key)
    {:noreply, socket |> assign(drafts: drafts, failed: failed) |> clear_flash(:error) |> load()}
  end

  def handle_event("save", %{"source" => source_key} = params, socket) do
    case Enum.find(socket.assigns.sources, &(&1.key == source_key)) do
      nil -> {:noreply, socket}
      source -> save(socket, source, Map.get(params, "setting_values", %{}))
    end
  end

  def handle_event("reset", %{"key" => key}, socket) do
    case Settings.reset(key, socket.assigns.current_scope) do
      :ok ->
        socket =
          socket
          |> drop_setting_draft(key)
          |> load()
          |> put_flash(:info, "Reset.")

        {:noreply, socket}

      {:error, :locked} ->
        {:noreply, put_flash(socket, :error, "The environment sets this one.")}

      {:error, :not_found} ->
        {:noreply, socket}

      {:error, message} when is_binary(message) ->
        {:noreply, put_flash(socket, :error, message)}
    end
  end

  def handle_event("test_storage", _params, socket) do
    cfg = Storage.config()

    case Storage.health_check() do
      :ok ->
        target = if cfg.bucket != "", do: "#{cfg.provider} (#{cfg.bucket})", else: cfg.provider

        {:noreply,
         socket
         |> clear_flash(:error)
         |> put_flash(:info, "Storage connection succeeded for #{target}.")}

      {:error, reason} ->
        {:noreply,
         socket
         |> clear_flash(:info)
         |> put_flash(:error, "Storage connection failed: #{format_storage_error(reason)}.")}
    end
  end

  # Forged or malformed events end here.
  def handle_event(_event, _params, socket), do: {:noreply, socket}

  defp apply_draft(socket, source, submitted) do
    existing = Map.get(socket.assigns.drafts, source.key, %{})
    updated = merge_submitted(existing, source, submitted)
    drafts = put_or_delete_draft(socket.assigns.drafts, source.key, updated)
    failed = Map.delete(socket.assigns.failed, source.key)

    socket |> assign(drafts: drafts, failed: failed) |> load()
  end

  defp merge_submitted(existing, source, submitted) do
    Enum.reduce(source.settings, existing, &merge_setting_param(&1, &2, source, submitted))
  end

  defp merge_setting_param(setting, acc, source, submitted) do
    field_name = name(setting)

    with true <- source.origins[setting.key] != :env,
         {:ok, value} <- Map.fetch(submitted, field_name) do
      string_value = if is_binary(value), do: value, else: ""

      if string_value == source.saved_params[field_name],
        do: Map.delete(acc, field_name),
        else: Map.put(acc, field_name, string_value)
    else
      _ -> acc
    end
  end

  defp drop_setting_draft(socket, key) do
    case String.split(key, ":", parts: 2) do
      [source_key, field_name] ->
        updated = socket.assigns.drafts |> Map.get(source_key, %{}) |> Map.delete(field_name)
        drafts = put_or_delete_draft(socket.assigns.drafts, source_key, updated)
        failed = Map.delete(socket.assigns.failed, source_key)
        assign(socket, drafts: drafts, failed: failed)

      _ ->
        socket
    end
  end

  defp put_or_delete_draft(drafts, source_key, map) when map == %{},
    do: Map.delete(drafts, source_key)

  defp put_or_delete_draft(drafts, source_key, map), do: Map.put(drafts, source_key, map)

  defp save(socket, source, submitted) when is_map(submitted) do
    editable = Enum.reject(source.settings, &Settings.locked?/1)

    cast =
      for setting <- editable,
          Map.has_key?(submitted, name(setting)),
          not (Setting.redacted?(setting) and submitted[name(setting)] == "") do
        {setting, Setting.cast(setting, submitted[name(setting)])}
      end

    case for({s, {:error, message}} <- cast, do: {name(s), {message, []}}) do
      [] ->
        changes =
          for {setting, {:ok, value}} <- cast, value != Settings.value(setting) do
            change_entry(setting, value)
          end

        apply_changes(socket, source, submitted, changes)

      errors ->
        kept = keep_submitted(submitted)
        failed = Map.put(socket.assigns.failed, source.key, {kept, errors, nil})

        {:noreply,
         socket
         |> assign(:failed, failed)
         |> load()
         |> put_flash(:error, "Not saved. Fix the errors under the fields.")}
    end
  end

  defp save(socket, _source, _submitted), do: {:noreply, socket}

  defp change_entry(setting, value) do
    if value == Settings.base_value(setting),
      do: {setting.key, :reset},
      else: {setting.key, value}
  end

  defp apply_changes(socket, source, submitted, changes) do
    case Settings.put_many(changes, socket.assigns.current_scope) do
      :ok ->
        drafts = Map.delete(socket.assigns.drafts, source.key)
        failed = Map.delete(socket.assigns.failed, source.key)

        {:noreply,
         socket
         |> assign(drafts: drafts, failed: failed)
         |> load()
         |> clear_flash(:error)
         |> put_flash(:info, "Saved.")}

      {:error, :locked} ->
        {:noreply, put_flash(socket, :error, "The environment sets one of these settings.")}

      {:error, message} when is_binary(message) ->
        kept = keep_submitted(submitted)
        failed = Map.put(socket.assigns.failed, source.key, {kept, [], message})

        {:noreply,
         socket
         |> assign(:failed, failed)
         |> load()
         |> put_flash(:error, message)}
    end
  end

  defp keep_submitted(submitted) do
    Map.new(submitted, fn {k, v} -> {k, if(is_binary(v), do: v, else: "")} end)
  end

  defp settings_path(opts) do
    query =
      opts
      |> Enum.reject(fn {_k, v} -> is_nil(v) or v == "" end)

    if query == [], do: ~p"/admin/settings", else: ~p"/admin/settings?#{query}"
  end

  defp blank_to_nil(string) do
    case String.trim(string) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.admin flash={@flash} current_scope={@current_scope} title="Settings" active={:settings}>
      <div class="settings-shell">
        <aside class="settings-rail" aria-label="Settings index">
          <div class="settings-rail-controls">
            <form
              id="settings-search"
              phx-change="search"
              phx-submit="search"
              class="settings-search-box"
            >
              <.icon name="hero-magnifying-glass-micro" class="settings-search-icon size-4" />
              <label for="settings-search-input" class="sr-only">Search settings</label>
              <input
                id="settings-search-input"
                type="search"
                name="q"
                value={@query}
                placeholder="Filter settings..."
                autocomplete="off"
                phx-debounce="150"
                class="settings-search-input"
              />
              <button
                :if={@query != ""}
                id="settings-search-clear"
                type="button"
                phx-click="clear_search"
                aria-label="Clear search"
                class="settings-search-clear"
              >
                <.icon name="hero-x-mark-micro" class="size-3.5" />
              </button>
            </form>

            <div class="settings-filter-group" role="group" aria-label="Filter by status">
              <button
                id="settings-filter-all"
                type="button"
                aria-pressed={to_string(@filter == :all)}
                phx-click="set_filter"
                phx-value-filter="all"
                class="settings-filter-btn"
              >
                <span>All</span>
                <span class="tabular-nums text-muted">{@totals.all}</span>
              </button>
              <button
                id="settings-filter-overridden"
                type="button"
                aria-pressed={to_string(@filter == :overridden)}
                phx-click="set_filter"
                phx-value-filter="overridden"
                class="settings-filter-btn"
              >
                <span>Changed</span>
                <span class="tabular-nums">{@totals.overridden}</span>
              </button>
              <button
                id="settings-filter-locked"
                type="button"
                aria-pressed={to_string(@filter == :locked)}
                phx-click="set_filter"
                phx-value-filter="locked"
                class="settings-filter-btn"
              >
                <span>Env</span>
                <span class="tabular-nums">{@totals.locked}</span>
              </button>
            </div>
          </div>

          <nav aria-label="Settings sections">
            <div class="nav-section-header hidden lg:block">// Sources</div>
            <div class="settings-source-list">
              <.link
                :for={source <- @sources}
                id={"settings-nav-#{source.key}"}
                patch={settings_path(section: source.key)}
                aria-current={(not @filtering? and source.key == @active_section) && "page"}
                class={[
                  "nav-item settings-source-link",
                  (not @filtering? and source.key == @active_section) && "active"
                ]}
              >
                <span class="truncate">{source.name}</span>
                <span class="flex shrink-0 items-center gap-1.5 font-mono text-[11px] tabular-nums">
                  <span
                    :if={source.overridden_count > 0}
                    class="text-primary"
                    title={"#{source.overridden_count} overridden"}
                  >
                    {source.overridden_count}
                    <span class="sr-only"> overridden,</span>
                  </span>
                  <span class="text-muted">{length(source.settings)}</span>
                </span>
              </.link>
            </div>
          </nav>

          <p class="settings-rail-note hidden lg:block">
            Settings pinned by an environment variable are read-only until the variable is unset.
          </p>
        </aside>

        <div class="min-w-0 space-y-4">
          <div
            :if={@filtering?}
            id="settings-filter-banner"
            class="flex flex-wrap items-center justify-between gap-2 rounded-md border border-base-300 bg-base-100 px-3 py-2 text-xs"
          >
            <span class="font-mono text-muted">
              {filter_summary(@visible_count, length(@visible_sources), @filter, @query)}
            </span>
            <.button
              id="settings-clear-filters"
              type="button"
              variant="ghost"
              size="sm"
              phx-click="clear_filters"
            >
              Clear filter
            </.button>
          </div>

          <.panel :if={@visible_sources == []} id="settings-empty">
            <.empty_state
              icon="hero-adjustments-horizontal"
              title={empty_title(@filter, @query)}
            >
              {empty_description(@filter, @query)}
              <:actions>
                <.button type="button" variant="outline" size="sm" phx-click="clear_filters">
                  Reset filters
                </.button>
              </:actions>
            </.empty_state>
          </.panel>

          <.source_panel
            :for={source <- @visible_sources}
            source={source}
            filtering?={@filtering?}
          />
        </div>
      </div>
    </Layouts.admin>
    """
  end

  attr :source, :map, required: true
  attr :filtering?, :boolean, required: true

  defp source_panel(assigns) do
    chunks = chunk_by_group(assigns.source.settings)
    group_count = Enum.count(chunks, fn {group, _settings} -> not is_nil(group) end)

    assigns = assign(assigns, chunks: chunks, has_multiple_groups?: group_count > 1)

    ~H"""
    <div id={"settings-panel-wrap-#{@source.key}"} phx-hook=".SettingsGroups">
      <.panel id={"settings-#{@source.key}"} title={@source.name} class="settings-panel">
        <:actions>
          <div class="flex flex-wrap items-center gap-2 font-mono text-[11px] normal-case tracking-normal text-muted">
            <span :if={@source.overridden_count > 0} class="text-primary">
              {@source.overridden_count} overridden
            </span>
            <span :if={@source.locked_count > 0}>
              {@source.locked_count} env
            </span>
            <span>{count_label(length(@source.settings), "setting")}</span>
            <.header_action :if={@source.action} source={@source} />
            <.button
              :if={@has_multiple_groups?}
              id={"settings-toggle-groups-#{@source.key}"}
              type="button"
              variant="ghost"
              size="sm"
              data-groups-toggle
              aria-expanded="true"
            >
              Collapse all
            </.button>
          </div>
        </:actions>

        <p :if={@source.description && not @filtering?} class="settings-panel-lead">
          {@source.description}
        </p>

        <.notice
          :if={@source.source_error}
          id={"settings-error-#{@source.key}"}
          kind="error"
          class="mb-4"
        >
          {@source.source_error}
        </.notice>

        <.form
          for={@source.form}
          id={"settings-form-#{@source.key}"}
          phx-change="change"
          phx-submit="save"
        >
          <input type="hidden" name="source" value={@source.key} />

          <%= for {group, settings} <- @chunks do %>
            <%= if group == nil do %>
              <div class="settings-rows">
                <.setting_row
                  :for={setting <- settings}
                  source={@source}
                  setting={setting}
                />
              </div>
            <% else %>
              <details
                id={"settings-group-#{@source.key}-#{slug(group)}"}
                open
                class="settings-group"
                phx-mounted={JS.ignore_attributes("open")}
              >
                <summary class="settings-group-summary">
                  <span class="flex items-center gap-1.5">
                    <.icon name="hero-chevron-right-micro" class="settings-group-chevron size-3.5" />
                    <span>// {group}</span>
                  </span>
                  <span class="flex items-center gap-2 font-mono text-[11px] normal-case tracking-normal tabular-nums">
                    <span
                      :if={group_override_count(settings, @source.origins) > 0}
                      class="text-primary"
                    >
                      {group_override_count(settings, @source.origins)} overridden
                    </span>
                    <span>{length(settings)}</span>
                  </span>
                </summary>
                <div class="settings-rows">
                  <.setting_row
                    :for={setting <- settings}
                    source={@source}
                    setting={setting}
                  />
                </div>
              </details>
            <% end %>
          <% end %>

          <div class="settings-footer">
            <div class="flex min-w-0 items-center gap-2 text-xs">
              <%= cond do %>
                <% @source.dirty_count > 0 -> %>
                  <span class="inline-flex items-center gap-1.5 font-mono text-primary">
                    <span class="size-1.5 rounded-full bg-primary" aria-hidden="true" />
                    {count_label(@source.dirty_count, "unsaved change")}
                  </span>
                <% @source.all_locked? -> %>
                  <span class="text-muted">
                    All settings in this section are locked by environment variables.
                  </span>
                <% true -> %>
                  <span class="text-muted">Changes apply across all nodes on save.</span>
              <% end %>
            </div>

            <div class="flex shrink-0 items-center gap-2">
              <.button
                :if={@source.dirty_count > 0}
                id={"settings-discard-#{@source.key}"}
                type="button"
                variant="ghost"
                size="sm"
                phx-click="discard"
                phx-value-source={@source.key}
              >
                Discard
              </.button>
              <.button
                id={"save-settings-#{@source.key}"}
                variant="primary"
                size="sm"
                phx-disable-with="Saving..."
                disabled={@source.all_locked?}
              >
                Save {String.downcase(@source.name)}
              </.button>
            </div>
          </div>
        </.form>
      </.panel>
    </div>
    <script :type={Phoenix.LiveView.ColocatedHook} name=".SettingsGroups">
      export default {
        mounted() {
          this.onClick = (event) => {
            const button = event.target.closest("[data-groups-toggle]")
            if (!button || !this.el.contains(button)) return

            const groups = this.groups()
            const shouldOpen = !groups.some((el) => el.open)
            groups.forEach((el) => {
              el.open = shouldOpen
            })
            this.sync()
          }

          this.onToggle = (event) => {
            if (event.target.matches?.("details.settings-group")) {
              this.sync()
            }
          }

          this.el.addEventListener("click", this.onClick)
          this.el.addEventListener("toggle", this.onToggle, true)
          this.sync()
        },

        updated() {
          this.sync()
        },

        destroyed() {
          this.el.removeEventListener("click", this.onClick)
          this.el.removeEventListener("toggle", this.onToggle, true)
        },

        groups() {
          return [...this.el.querySelectorAll("details.settings-group")]
        },

        sync() {
          const button = this.el.querySelector("[data-groups-toggle]")
          if (!button) return

          const anyOpen = this.groups().some((el) => el.open)
          button.textContent = anyOpen ? "Collapse all" : "Expand all"
          button.setAttribute("aria-expanded", String(anyOpen))
        }
      }
    </script>
    """
  end

  attr :source, :map, required: true
  attr :setting, Setting, required: true

  defp setting_row(assigns) do
    field_name = name(assigns.setting)
    origin = assigns.source.origins[assigns.setting.key]
    base_value = assigns.source.base_values[assigns.setting.key]
    field = assigns.source.form[field_name]
    desc_id = "setting-desc-#{assigns.source.key}-#{field_name}"

    assigns =
      assign(assigns,
        field_name: field_name,
        origin: origin,
        locked: origin == :env,
        base_value: base_value,
        field: field,
        desc_id: desc_id
      )

    ~H"""
    <div
      id={"setting-#{@source.key}-#{@field_name}"}
      class={["settings-row", @origin == :override && "settings-row-overridden"]}
    >
      <div class="min-w-0">
        <div class="flex flex-wrap items-baseline gap-x-2 gap-y-0.5">
          <label for={@field.id} class="text-sm font-medium text-base-content">
            {@setting.label}
          </label>
          <code class="font-mono text-[11px] text-muted">{@setting.key}</code>
        </div>
        <p id={@desc_id} class="mt-0.5 text-xs leading-relaxed text-muted">
          {@setting.description}
        </p>
        <p
          :if={@locked}
          class="mt-1.5 inline-flex items-center gap-1 font-mono text-[11px] text-muted"
        >
          <.icon name="hero-lock-closed-micro" class="size-3.5 shrink-0" />
          <span>Set by <code>{@setting.env}</code></span>
        </p>
        <p :if={@origin == :override} class="mt-1 font-mono text-[11px] text-muted">
          Base value: <code>{format_value(@base_value)}</code>
        </p>
      </div>

      <div class="settings-row-control min-w-0">
        <.setting_control
          setting={@setting}
          field={@field}
          locked={@locked}
          desc_id={@desc_id}
        />
      </div>

      <div class="settings-row-status">
        <.status_badge
          id={"setting-origin-#{@source.key}-#{@field_name}"}
          kind={if(@origin == :override, do: "primary", else: "neutral")}
        >
          {origin_label(@origin)}
        </.status_badge>
        <.button
          :if={@origin == :override}
          id={"setting-reset-#{@source.key}-#{@field_name}"}
          type="button"
          variant="ghost"
          size="sm"
          phx-click="reset"
          phx-value-key={@setting.key}
          aria-label={"Reset #{@setting.label}"}
        >
          Reset
        </.button>
      </div>
    </div>
    """
  end

  attr :setting, Setting, required: true
  attr :field, Phoenix.HTML.FormField, required: true
  attr :locked, :boolean, required: true
  attr :desc_id, :string, required: true

  defp setting_control(%{setting: setting} = assigns)
       when setting.redact or setting.type == :secret do
    ~H"""
    <.input
      field={@field}
      type="password"
      value=""
      autocomplete="new-password"
      disabled={@locked}
      aria-describedby={@desc_id}
    />
    """
  end

  defp setting_control(%{setting: %{type: type}} = assigns) when type in [:textarea, :json] do
    ~H"""
    <.input field={@field} type="textarea" disabled={@locked} aria-describedby={@desc_id} />
    """
  end

  defp setting_control(%{setting: %Setting{type: :boolean}} = assigns) do
    ~H"""
    <div class="pt-0.5">
      <.switch
        field={@field}
        label={@setting.label}
        inline
        disabled={@locked}
        aria-describedby={@desc_id}
      />
    </div>
    """
  end

  defp setting_control(%{setting: %Setting{type: type}} = assigns)
       when type in [:integer, :float] do
    ~H"""
    <div class="max-w-36">
      <.input
        field={@field}
        type="number"
        step={if @setting.type == :float, do: "any", else: "1"}
        min={@setting.min}
        max={@setting.max}
        autocomplete="off"
        disabled={@locked}
        aria-describedby={@desc_id}
        class="ui-input font-mono tabular-nums"
      />
    </div>
    """
  end

  defp setting_control(%{setting: %Setting{type: :string, options: options}} = assigns)
       when is_list(options) do
    ~H"""
    <div class="max-w-52">
      <.input
        field={@field}
        type="select"
        options={Setting.select_options(@setting)}
        disabled={@locked}
        aria-describedby={@desc_id}
      />
    </div>
    """
  end

  defp setting_control(assigns) do
    short? = is_integer(assigns.setting.max_length) and assigns.setting.max_length <= 6
    assigns = assign(assigns, :short?, short?)

    ~H"""
    <div class={@short? && "max-w-28"}>
      <.input
        field={@field}
        type="text"
        maxlength={@setting.max_length}
        autocomplete="off"
        disabled={@locked}
        aria-describedby={@desc_id}
        class={if(@short?, do: "ui-input font-mono", else: nil)}
      />
    </div>
    """
  end

  defp chunk_by_group(settings) do
    settings
    |> Enum.chunk_by(& &1.group)
    |> Enum.map(fn [first | _] = chunk -> {first.group, chunk} end)
  end

  defp group_override_count(settings, origins) do
    Enum.count(settings, &(origins[&1.key] == :override))
  end

  defp slug(text) do
    text
    |> String.downcase()
    |> String.replace(~r/[^a-z0-9]+/, "-")
    |> String.trim("-")
  end

  defp filter_summary(count, source_count, filter, query) do
    base =
      case filter do
        :overridden -> "#{count_label(count, "overridden setting")}"
        :locked -> "#{count_label(count, "environment-locked setting")}"
        :all -> "#{count_label(count, "matching setting")}"
      end

    in_sources =
      if source_count > 0,
        do: " across #{count_label(source_count, "source")}",
        else: ""

    trimmed = String.trim(query)
    for_query = if trimmed != "", do: " for \"#{trimmed}\"", else: ""

    "Showing #{base}#{in_sources}#{for_query}"
  end

  defp empty_title(:overridden, ""), do: "No overridden settings"
  defp empty_title(:locked, ""), do: "No environment-locked settings"
  defp empty_title(_filter, _query), do: "No matching settings"

  defp empty_description(:overridden, ""),
    do: "Every setting is currently using its configured value or built-in default."

  defp empty_description(:locked, ""),
    do: "No settings are currently pinned by environment variables."

  defp empty_description(_filter, query),
    do:
      "Try a different keyword or reset the active filter#{if String.trim(query) != "", do: " to browse all sources", else: ""}."

  defp count_label(1, singular), do: "1 #{singular}"
  defp count_label(n, singular), do: "#{n} #{singular}s"

  defp format_value(true), do: "on"
  defp format_value(false), do: "off"
  defp format_value(value) when is_map(value) or is_list(value), do: Jason.encode!(value)
  defp format_value(value), do: to_string(value)

  defp origin_label(:override), do: "Overridden"
  defp origin_label(:env), do: "Environment"
  defp origin_label(:config), do: "Config"
  defp origin_label(:default), do: "Default"

  defp format_storage_error(:missing_bucket), do: "bucket name is not configured"
  defp format_storage_error(:missing_credentials), do: "access key credentials are not set in env"
  defp format_storage_error(:missing_endpoint), do: "endpoint or R2 account ID is not configured"
  defp format_storage_error(:invalid_endpoint), do: "custom endpoint URL is invalid"
  defp format_storage_error({:http_error, status, _body}), do: "HTTP #{status} from provider"
  defp format_storage_error(reason), do: inspect(reason)
end
