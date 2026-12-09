defmodule GoodBaseWeb.Admin.EmailTemplatesLive.Index do
  @moduledoc """
  Every email the installation sends, for superadmins: whether it uses its
  built-in wording or an override, and whether an override failed to render
  when it was last sent. Each opens in `EmailTemplatesLive.Edit`.

  An override whose template left the catalog is listed last and can only be
  deleted.
  """
  use GoodBaseWeb, :live_view

  alias GoodBase.EmailTemplates

  @impl true
  def mount(_params, _session, socket) do
    {:ok, socket |> assign(page_title: "Email templates", delete_key: nil) |> load()}
  end

  defp load(socket),
    do: assign(socket, rows: EmailTemplates.list(), email_layout: EmailTemplates.get_layout())

  @impl true
  def handle_event("ask_delete", %{"key" => key}, socket) when is_binary(key) do
    orphan? = Enum.any?(socket.assigns.rows, &(&1.template == nil and &1.override.key == key))
    {:noreply, assign(socket, :delete_key, if(orphan?, do: key))}
  end

  def handle_event("cancel_delete", _params, socket),
    do: {:noreply, assign(socket, :delete_key, nil)}

  def handle_event("delete", %{"key" => key}, socket) when is_binary(key) do
    :ok = EmailTemplates.reset(key)

    {:noreply,
     socket |> assign(:delete_key, nil) |> load() |> put_flash(:info, "Override #{key} deleted.")}
  end

  # Forged or malformed events end here.
  def handle_event(_event, _params, socket), do: {:noreply, socket}

  defp row_id(%{template: nil, override: override}), do: "email-template-#{dom(override.key)}"
  defp row_id(%{template: template}), do: "email-template-#{dom(template.key)}"

  defp dom(key), do: String.replace(key, ":", "-")

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.admin
      flash={@flash}
      current_scope={@current_scope}
      title="Email templates"
      active={:email_templates}
    >
      <p class="text-sm text-muted">
        Every email is a Liquid template. Override its subject, text or HTML here;
        any part you leave alone keeps the built-in wording, and an override that fails
        to render when an email is sent falls back to it.
      </p>

      <.panel id="email-layout" title="Layout" icon="hero-rectangle-group">
        <div class="flex flex-wrap items-center justify-between gap-3">
          <p class="text-sm">
            <.text_link id="email-layout-link" navigate={~p"/admin/email-templates/layout"}>
              HTML layout
            </.text_link>
            <span class="text-muted">
              wraps the HTML body of every email below: your logo, colors and footer go here.
            </span>
          </p>
          <div class="flex gap-1">
            <.status_badge
              id="email-layout-status"
              kind={if(@email_layout, do: "primary", else: "neutral")}
            >
              {if @email_layout, do: "Customized", else: "Default"}
            </.status_badge>
            <.status_badge
              :if={@email_layout && @email_layout.last_fallback_at}
              id="email-layout-fallback"
              kind="error"
            >
              Fell back
            </.status_badge>
          </div>
        </div>
      </.panel>

      <.table id="email-templates" rows={@rows} row_id={&row_id/1}>
        <:col :let={row} label="Email">
          <%= if row.template do %>
            <.text_link
              id={"email-template-link-#{dom(row.template.key)}"}
              navigate={~p"/admin/email-templates/#{row.template.key}"}
            >
              {row.template.label}
            </.text_link>
            <p class="text-xs text-muted">{row.template.description}</p>
          <% else %>
            <span class="text-muted">No longer sent</span>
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
        id="delete-email-template"
        title="Delete override"
        confirm_label="Delete override"
        on_confirm={JS.push("delete", value: %{key: @delete_key})}
        on_cancel="cancel_delete"
      >
        No email uses <strong>{@delete_key}</strong>
        any more, so deleting it changes nothing that is sent.
      </.confirm_dialog>
    </Layouts.admin>
    """
  end

  defp status(%{template: nil}), do: "Unused"
  defp status(%{override: nil}), do: "Default"
  defp status(_row), do: "Customized"
end
