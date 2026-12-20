defmodule GoodBaseWeb.Admin.TemplatesLive.Index do
  @moduledoc """
  Every template registered in `GoodBase.Templates.Catalog`, across all kinds
  (emails, SMS, view components, and any user-registered kinds), for
  superadmins: whether each uses its built-in default or an override, and
  whether an override fell back to its default when last rendered.

  Filterable by kind via `?kind=<kind_key>`. Any kind that declares an
  `index_panel_component/0` (such as the HTML email layout panel) renders it
  above the table when that kind is visible. An override whose template left
  the catalog is listed last under "All" and can only be deleted.
  """
  use GoodBaseWeb, :live_view

  alias GoodBase.Templates
  alias GoodBase.Templates.Catalog

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     assign(socket,
       page_title: "Templates",
       active_kind: nil,
       kinds: Catalog.kinds(),
       kind_counts: %{},
       total_count: 0,
       rows: [],
       index_panels: [],
       delete_key: nil
     )}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    kinds = Catalog.kinds()
    active_kind = normalize_kind(params["kind"], kinds)

    {:noreply,
     socket
     |> assign(kinds: kinds, active_kind: active_kind)
     |> load()}
  end

  defp load(socket) do
    %{kinds: kinds, active_kind: active_kind} = socket.assigns
    all_templates = Catalog.all()
    kind_counts = Enum.frequencies_by(all_templates, & &1.kind)
    rows = Templates.list(kind: active_kind)

    visible_kinds =
      if active_kind do
        Enum.filter(kinds, &(&1.key() == active_kind))
      else
        kinds
      end

    index_panels =
      for kind <- visible_kinds,
          function_exported?(kind, :index_panel_component, 0),
          {mod, fun} <- [kind.index_panel_component()],
          is_atom(mod) and is_atom(fun) do
        {kind.key(), mod, fun}
      end

    assign(socket,
      rows: rows,
      kind_counts: kind_counts,
      total_count: length(all_templates),
      index_panels: index_panels
    )
  end

  @impl true
  def handle_event("ask_delete", %{"key" => key}, socket) when is_binary(key) do
    orphan? = Enum.any?(socket.assigns.rows, &(&1.template == nil and &1.override.key == key))
    {:noreply, assign(socket, :delete_key, if(orphan?, do: key))}
  end

  def handle_event("cancel_delete", _params, socket),
    do: {:noreply, assign(socket, :delete_key, nil)}

  def handle_event("delete", %{"key" => key}, socket) when is_binary(key) do
    :ok = Templates.reset(key, socket.assigns.current_scope)

    {:noreply,
     socket
     |> assign(:delete_key, nil)
     |> load()
     |> put_flash(:info, "Override #{key} deleted.")}
  end

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  defp normalize_kind(nil, _kinds), do: nil
  defp normalize_kind("", _kinds), do: nil

  defp normalize_kind(key, kinds) when is_binary(key) do
    if Enum.any?(kinds, &(&1.key() == key)), do: key, else: nil
  end

  defp normalize_kind(_other, _kinds), do: nil

  defp row_id(%{template: nil, override: override}), do: "template-#{dom(override.key)}"
  defp row_id(%{template: template}), do: "template-#{dom(template.key)}"

  defp dom(key), do: String.replace(key, ":", "-")

  defp active_kind_module(nil, _kinds), do: nil
  defp active_kind_module(key, kinds), do: Enum.find(kinds, &(&1.key() == key))

  @impl true
  def render(assigns) do
    assigns =
      assign(assigns, :active_kind_mod, active_kind_module(assigns.active_kind, assigns.kinds))

    ~H"""
    <Layouts.admin
      flash={@flash}
      current_scope={@current_scope}
      title="Templates"
      active={:templates}
    >
      <p class="text-sm text-muted">
        Every template is a Liquid template backed by built-in defaults in code. Override any part
        here; parts left blank or equal to the default keep the built-in wording, and an override
        that fails to render falls back to it.
      </p>

      <nav aria-label="Template kinds" class="ui-tab-list">
        <.link
          id="templates-tab-all"
          patch={~p"/admin/templates"}
          aria-current={is_nil(@active_kind) && "page"}
          class="ui-tab"
        >
          All <span class="ml-1 text-muted tabular-nums">({@total_count})</span>
        </.link>
        <.link
          :for={kind <- @kinds}
          id={"templates-tab-#{kind.key()}"}
          patch={~p"/admin/templates?kind=#{kind.key()}"}
          aria-current={@active_kind == kind.key() && "page"}
          class="ui-tab"
        >
          {kind.plural_label()}
          <span class="ml-1 text-muted tabular-nums">({Map.get(@kind_counts, kind.key(), 0)})</span>
        </.link>
      </nav>

      <div :for={{_kind_key, mod, fun} <- @index_panels}>
        {apply(mod, fun, [%{__changed__: nil}])}
      </div>

      <.notice :if={@rows == [] and @active_kind_mod != nil} id="templates-empty-kind" kind="info">
        No {@active_kind_mod.plural_label() |> String.downcase()} templates are registered yet.
        Register a <code>GoodBase.Templates.Source</code>
        in <code>config :goodbase, GoodBase.Templates, sources: [...]</code>
        to add them.
      </.notice>

      <.table :if={@rows != []} id="templates" rows={@rows} row_id={&row_id/1}>
        <:col :let={row} label="Template">
          <%= if row.template do %>
            <div class="min-w-0 text-right md:text-left">
              <.text_link
                id={"template-link-#{dom(row.template.key)}"}
                navigate={~p"/admin/templates/#{row.template.key}"}
              >
                {row.template.label}
              </.text_link>
              <p class="text-xs text-muted">{row.template.description}</p>
            </div>
          <% else %>
            <span class="text-muted">No longer used</span>
          <% end %>
        </:col>
        <:col :let={row} label="Kind">
          <%= if row.kind do %>
            <.tag>{row.kind.label()}</.tag>
          <% else %>
            <span class="text-muted">—</span>
          <% end %>
        </:col>
        <:col :let={row} label="Key">
          <span class="font-mono text-xs">{(row.template || row.override).key}</span>
        </:col>
        <:col :let={row} label="Group">
          <span class="text-muted">{row.source || "—"}</span>
        </:col>
        <:col :let={row} label="Status">
          <div class="flex flex-wrap gap-1">
            <.status_badge
              id={"#{row_id(row)}-status"}
              kind={if(row.override, do: "primary", else: "neutral")}
            >
              {status(row)}
            </.status_badge>
            <.status_badge
              :if={row.override && row.override.last_fallback_at}
              id={"#{row_id(row)}-fallback"}
              kind="error"
            >
              Fell back
            </.status_badge>
          </div>
        </:col>
        <:col :let={row} label="Updated (UTC)">
          <span :if={row.override} class="whitespace-nowrap font-mono text-xs tabular-nums">
            {Calendar.strftime(row.override.updated_at, "%Y-%m-%d %H:%M")}
          </span>
        </:col>
        <:action :let={row}>
          <.button
            :if={row.template == nil}
            id={"delete-#{row_id(row)}"}
            type="button"
            variant="ghost"
            size="sm"
            icon="hero-trash-mini"
            phx-click="ask_delete"
            phx-value-key={row.override.key}
            aria-label={"Delete override #{row.override.key}"}
          >
            Delete
          </.button>
        </:action>
      </.table>

      <.confirm_dialog
        :if={@delete_key}
        id="delete-template"
        title="Delete override"
        confirm_label="Delete override"
        on_confirm={JS.push("delete", value: %{key: @delete_key})}
        on_cancel="cancel_delete"
      >
        No template uses <strong>{@delete_key}</strong>
        any more, so deleting it changes nothing that is rendered.
      </.confirm_dialog>
    </Layouts.admin>
    """
  end

  defp status(%{template: nil}), do: "Unused"
  defp status(%{override: nil}), do: "Default"
  defp status(_row), do: "Customized"
end
