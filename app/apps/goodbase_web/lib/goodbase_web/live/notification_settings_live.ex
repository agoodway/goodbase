defmodule GoodBaseWeb.NotificationSettingsLive do
  @moduledoc """
  The viewer's own notification settings in the current account: for every
  kind, grouped by source, whether it shows in the app and how it is
  emailed. Open to every member with no permission.

  Each change saves at once through `GoodBase.Notifications`. A kind the
  viewer's roles don't allow is shown locked, with its stored values; the
  locks follow role changes live (`permissions_changed/1`).
  """
  use GoodBaseWeb, :live_view

  alias GoodBase.Notifications
  alias GoodBase.Notifications.Catalog

  @email_options [{"Immediately", "immediate"}, {"Digest", "digest"}, {"Off", "off"}]
  @locked_text "Your roles don't include this notification. An account admin can change that."

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(
       page_title: "Notification settings",
       active_nav: :notification_settings,
       breadcrumbs: [%{label: "Notification settings"}]
     )
     |> load_preferences()}
  end

  @doc false
  # Called by `GoodBaseWeb.UserAuth` once `current_scope` was reloaded.
  @spec permissions_changed(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def permissions_changed(socket), do: load_preferences(socket)

  defp load_preferences(socket) do
    assign_preferences(socket, Notifications.preferences(socket.assigns.current_scope))
  end

  defp assign_preferences(socket, preferences) do
    by_kind = Map.new(preferences, &{&1.kind.name, &1})

    groups =
      for {source, kinds} <- Catalog.grouped() do
        %{
          key: source.key(),
          name: source.name(),
          rows: Enum.map(kinds, &Map.fetch!(by_kind, &1.name))
        }
      end

    assign(socket, groups: groups, all_locked?: Enum.all?(preferences, &(not &1.allowed)))
  end

  @impl true
  def handle_event("set_in_app", %{"kind" => kind, "on" => on}, socket) do
    save(socket, [
      %{kind: kind, channel: :in_app, delivery: if(on == "true", do: :immediate, else: :off)}
    ])
  end

  def handle_event("set_email", %{"kind" => kind, "email" => delivery}, socket) do
    save(socket, [%{kind: kind, channel: :email, delivery: delivery}])
  end

  def handle_event("reset", %{"kind" => kind}, socket) do
    if Catalog.kind?(kind),
      do: result(socket, Notifications.reset_kind(socket.assigns.current_scope, kind)),
      else: result(socket, {:error, {:invalid, []}})
  end

  def handle_event(_event, _params, socket),
    do: result(socket, {:error, {:invalid, []}})

  defp save(socket, entries),
    do: result(socket, Notifications.update_preferences(socket.assigns.current_scope, entries))

  defp result(socket, {:ok, preferences}) do
    {:noreply, socket |> assign_preferences(preferences) |> put_flash(:info, "Saved.")}
  end

  defp result(socket, {:error, :unauthorized}) do
    {:noreply,
     socket
     |> put_flash(:error, "Unable to access this account.")
     |> redirect(to: ~p"/dashboard")}
  end

  defp result(socket, {:error, _invalid}) do
    {:noreply,
     socket |> load_preferences() |> put_flash(:error, "That setting could not be saved.")}
  end

  ## Rendering

  @impl true
  def render(assigns) do
    assigns = assign(assigns, email_options: @email_options, locked_text: @locked_text)

    ~H"""
    <div id="notification-settings" class="space-y-6">
      <.header icon="hero-bell">
        Notification settings
        <:subtitle>
          What reaches you from {@current_account.name}. Changes save at once and apply to
          notifications sent from now on.
        </:subtitle>
      </.header>

      <.notice :if={@all_locked?} id="notification-settings-none" kind="info">
        You don't receive any notifications in this account.
      </.notice>

      <.panel :for={group <- @groups} id={"notification-source-#{group.key}"} title={group.name}>
        <ul class="-my-1 divide-y divide-base-300/60">
          <.kind_row
            :for={row <- group.rows}
            row={row}
            email_options={@email_options}
            locked_text={@locked_text}
          />
        </ul>
      </.panel>
    </div>
    """
  end

  attr :row, :map, required: true
  attr :email_options, :list, required: true
  attr :locked_text, :string, required: true

  defp kind_row(assigns) do
    row = assigns.row
    dom = "kind-" <> String.replace(row.kind.name, ":", "-")

    assigns =
      assign(assigns,
        dom: dom,
        kind: row.kind,
        locked?: not row.allowed,
        overridden?: row.in_app.source == :override or row.email.source == :override,
        described: if(row.allowed, do: nil, else: "#{dom}-locked")
      )

    ~H"""
    <li id={@dom} class="space-y-3 py-3" data-locked={@locked? && "true"}>
      <div class="min-w-0 space-y-0.5">
        <p class="flex items-center gap-2 text-sm font-medium">
          <.icon :if={@locked?} name="hero-lock-closed-mini" class="size-4 text-muted" />
          {@kind.label}
        </p>
        <p class="text-xs text-muted">{@kind.description}</p>
        <p :if={@locked?} id={"#{@dom}-locked"} class="text-xs text-muted">{@locked_text}</p>
      </div>

      <div class="flex flex-wrap items-start gap-x-6 gap-y-3">
        <div class="w-36 space-y-1">
          <p class="ui-field-label" id={"#{@dom}-in-app-label"}>In app</p>
          <div class="flex items-center gap-2">
            <.switch
              id={"#{@dom}-in-app"}
              checked={@row.in_app.delivery == :immediate}
              label={"Show “#{@kind.label}” in the app"}
              disabled={@locked?}
              aria-describedby={@described}
              phx-click="set_in_app"
              phx-value-kind={@kind.name}
              phx-value-on={to_string(@row.in_app.delivery != :immediate)}
            />
            <.source_marker id={"#{@dom}-in-app-source"} entry={@row.in_app} />
          </div>
        </div>

        <form id={"#{@dom}-email-form"} phx-change="set_email" class="min-w-40 space-y-1">
          <input type="hidden" name="kind" value={@kind.name} />
          <.input
            id={"#{@dom}-email"}
            type="select"
            name="email"
            label="Email"
            value={Atom.to_string(@row.email.delivery)}
            options={@email_options}
            disabled={@locked?}
            aria-describedby={@described}
            phx-debounce="400"
          />
          <.source_marker id={"#{@dom}-email-source"} entry={@row.email} />
        </form>

        <.button
          :if={@overridden?}
          id={"#{@dom}-reset"}
          type="button"
          variant="ghost"
          size="sm"
          class="self-center"
          disabled={@locked?}
          aria-describedby={@described}
          phx-click="reset"
          phx-value-kind={@kind.name}
        >
          Reset
        </.button>
      </div>
      <p :if={@row.email.delivery == :digest} id={"#{@dom}-digest-hint"} class="text-xs text-muted">
        Digest emails start in a later release. Until then these show only in the app.
      </p>
    </li>
    """
  end

  attr :id, :string, required: true
  attr :entry, :map, required: true

  defp source_marker(assigns) do
    ~H"""
    <span id={@id} class="font-mono text-[11px] uppercase tracking-wide text-muted">
      {if @entry.source == :override, do: "Custom", else: "Default"}
    </span>
    """
  end
end
