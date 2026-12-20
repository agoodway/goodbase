defmodule GoodBaseWeb.NotificationSettingsLive do
  @moduledoc """
  The viewer's own notification settings in the current account: for every
  kind, grouped by source, whether it shows in the app and how it is
  emailed. Open to every member with no permission.

  Each change saves at once through `GoodBase.Notifications`. A kind the
  viewer's roles don't allow is shown locked, with its stored values; the
  locks follow role changes live (`permissions_changed/1`).

  The Email digest panel edits the viewer's digest schedule and saves with
  its button. Without a saved schedule, its time zone starts as the
  browser's (the `time_zone` LiveSocket connect param).
  """
  use GoodBaseWeb, :live_view

  alias GoodBase.Notifications
  alias GoodBase.Notifications.Catalog
  alias GoodBase.TimeZone

  @email_options [{"Immediately", "immediate"}, {"Digest", "digest"}, {"Off", "off"}]
  @locked_text "Your roles don't include this notification. An account admin can change that."

  @cadences [{"Daily", "daily"}, {"Weekdays", "weekdays"}, {"Weekly", "weekly"}]
  @weekdays Enum.zip(~w(Monday Tuesday Wednesday Thursday Friday Saturday Sunday), 1..7)
  @send_times for h <- 0..23,
                  m <- [0, 15, 30, 45],
                  do: :io_lib.format("~2..0B:~2..0B", [h, m]) |> to_string()

  @impl true
  def mount(_params, _session, socket) do
    browser_zone =
      if connected?(socket),
        do: TimeZone.normalize_browser(get_connect_params(socket)["time_zone"])

    {:ok,
     socket
     |> assign(
       page_title: "Notification settings",
       active_nav: :notification_settings,
       breadcrumbs: [%{label: "Notification settings"}],
       browser_zone: browser_zone
     )
     |> load_preferences()
     |> load_digest()}
  end

  defp load_digest(socket) do
    scope = socket.assigns.current_scope
    digest = Notifications.digest_schedule(scope)

    # Without a saved schedule or explicit user/account time zone, start from the browser's zone.
    use_browser_zone? =
      not digest.active and
        is_binary(socket.assigns.browser_zone) and
        is_nil(scope.user.time_zone) and
        scope.account.time_zone == TimeZone.default()

    attrs =
      if use_browser_zone?,
        do: %{"time_zone" => socket.assigns.browser_zone},
        else: %{}

    socket
    |> assign(digest: digest)
    |> assign_digest_form(Notifications.change_digest_schedule(scope, attrs))
  end

  defp assign_digest_form(socket, changeset),
    do: assign(socket, digest_form: to_form(changeset, as: :digest))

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
      for {source, kinds} <- Catalog.grouped(),
          kinds = Enum.filter(kinds, &(&1.scope == :account)),
          kinds != [] do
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

  def handle_event(
        "set_channel",
        %{"kind" => kind, "channel" => channel, "delivery" => delivery},
        socket
      ) do
    save(socket, [%{kind: kind, channel: channel, delivery: delivery}])
  end

  def handle_event("set_email", %{"kind" => kind, "email" => delivery}, socket) do
    save(socket, [%{kind: kind, channel: :email, delivery: delivery}])
  end

  def handle_event("reset", %{"kind" => kind}, socket) do
    if Catalog.kind?(kind),
      do: result(socket, Notifications.reset_kind(socket.assigns.current_scope, kind)),
      else: result(socket, {:error, {:invalid, []}})
  end

  def handle_event("validate_digest", %{"digest" => attrs}, socket) do
    changeset =
      socket.assigns.current_scope
      |> Notifications.change_digest_schedule(attrs)
      |> Map.put(:action, :validate)

    {:noreply, assign_digest_form(socket, changeset)}
  end

  def handle_event("save_digest", %{"digest" => attrs}, socket) do
    case Notifications.update_digest_schedule(socket.assigns.current_scope, attrs) do
      {:ok, _schedule} ->
        {:noreply, socket |> load_digest() |> put_flash(:info, "Digest schedule saved.")}

      {:error, %Ecto.Changeset{} = changeset} ->
        {:noreply,
         socket
         |> assign_digest_form(changeset)
         |> put_flash(:error, "Check the digest schedule and save again.")}

      {:error, reason} ->
        result(socket, {:error, reason})
    end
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
    assigns =
      assign(assigns,
        email_options: @email_options,
        locked_text: @locked_text,
        cadences: @cadences,
        weekdays: @weekdays,
        send_times: @send_times,
        time_zones: time_zone_options(assigns)
      )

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
            digest_on={@digest.enabled}
          />
        </ul>
      </.panel>

      <.panel id="notification-digest" title="Email digest">
        <div class="space-y-4">
          <p :if={!@digest.active} id="digest-inactive" class="text-sm text-muted">
            Not active yet: save to start digests.
          </p>
          <p :if={@digest.active and !@digest.enabled} id="digest-off" class="text-sm text-muted">
            Digests are off.
          </p>
          <p :if={@digest.active and @digest.enabled} id="digest-next-send" class="text-sm">
            Next digest: {next_send_text(@digest)}
          </p>

          <.form
            for={@digest_form}
            id="digest-form"
            phx-change="validate_digest"
            phx-submit="save_digest"
            class="space-y-4"
          >
            <.input
              field={@digest_form[:enabled]}
              id="digest-enabled"
              type="checkbox"
              label="Send me a digest email"
            />
            <div class="grid gap-4 sm:grid-cols-2">
              <.input
                field={@digest_form[:cadence]}
                id="digest-cadence"
                type="select"
                label="Cadence"
                options={@cadences}
              />
              <.input
                :if={weekly?(@digest_form)}
                field={@digest_form[:weekday]}
                id="digest-weekday"
                type="select"
                label="Weekday"
                options={@weekdays}
              />
              <.input
                field={@digest_form[:send_time]}
                id="digest-send-time"
                type="select"
                label="Send time"
                options={@send_times}
                value={hh_mm(@digest_form[:send_time].value)}
              />
              <.input
                field={@digest_form[:time_zone]}
                id="digest-time-zone"
                type="select"
                label="Time zone"
                options={@time_zones}
              />
            </div>
            <.button id="save-digest" type="submit" variant="primary" phx-disable-with="Saving...">
              Save digest schedule
            </.button>
          </.form>
        </div>
      </.panel>
    </div>
    """
  end

  attr :row, :map, required: true
  attr :email_options, :list, required: true
  attr :locked_text, :string, required: true
  attr :digest_on, :boolean, required: true

  defp kind_row(assigns) do
    row = assigns.row
    dom = "kind-" <> String.replace(row.kind.name, ":", "-")

    assigns =
      assign(assigns,
        dom: dom,
        kind: row.kind,
        locked?: not row.allowed,
        overridden?: Enum.any?(Map.keys(row.kind.defaults), &(row[&1].source == :override)),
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

        <form
          :for={key <- Map.keys(@kind.defaults) -- [:email, :in_app]}
          id={"#{@dom}-#{key}-form"}
          phx-change="set_channel"
          class="min-w-40 space-y-1"
        >
          <input type="hidden" name="kind" value={@kind.name} />
          <input type="hidden" name="channel" value={key} />
          <.input
            id={"#{@dom}-#{key}"}
            type="select"
            name="delivery"
            label={Catalog.adapter(key).label()}
            value={to_string(@row[key].delivery)}
            options={
              Enum.map(Catalog.deliveries(key), &{String.capitalize(to_string(&1)), to_string(&1)})
            }
            disabled={@locked?}
          />
          <.source_marker id={"#{@dom}-#{key}-source"} entry={@row[key]} />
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
        {if @digest_on,
          do: "Sent in your digest.",
          else: "Digests are off, so these show only in the app."}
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

  defp weekly?(form), do: to_string(form[:cadence].value) == "weekly"

  defp hh_mm(%Time{} = time), do: Calendar.strftime(time, "%H:%M")
  defp hh_mm(value) when is_binary(value), do: String.slice(value, 0, 5)
  defp hh_mm(_value), do: nil

  defp time_zone_options(assigns) do
    current = to_string(assigns.digest_form[:time_zone].value)
    TimeZone.options([assigns.browser_zone, assigns.digest.time_zone, current])
  end

  defp next_send_text(%{next_send_at: at, time_zone: zone}) do
    local = DateTime.shift_zone!(at, zone)
    "#{Calendar.strftime(local, "%A, %B %-d at %H:%M")} (#{zone})"
  end
end
