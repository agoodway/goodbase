defmodule GoodBaseWeb.UserLive.Settings do
  @moduledoc """
  Account settings: change email and password. Requires sudo mode.
  """
  use GoodBaseWeb, :live_view

  on_mount {GoodBaseWeb.UserAuth, :require_sudo_mode}

  alias GoodBase.Accounts
  alias GoodBase.TimeZone

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope}>
      <.header>
        Settings
        <:subtitle>Manage your preferences, email address, and password.</:subtitle>
      </.header>

      <.panel id="time_zone_panel" title="Time zone" icon="hero-globe-alt">
        <.form
          for={@preferences_form}
          id="preferences_form"
          phx-change="validate_preferences"
          phx-submit="update_preferences"
          class="space-y-4"
        >
          <.combobox
            field={@preferences_form[:time_zone]}
            id="user-time-zone"
            label="Time zone"
            options={@time_zone_options}
            placeholder="Account default"
            clearable
            hint="Used across every account you belong to. Leave blank to inherit each account's default time zone."
          />
          <p id="user-time-zone-preview" class="font-mono text-xs text-muted">
            {time_zone_preview(@selected_time_zone)}
          </p>
          <.form_actions>
            <.button
              :if={@browser_zone && @browser_zone != @selected_time_zone}
              id="use-browser-time-zone"
              type="button"
              variant="ghost"
              size="sm"
              phx-click="use_browser_time_zone"
            >
              Use detected ({@browser_zone})
            </.button>
            <.button id="save-time-zone" variant="primary" phx-disable-with="Saving...">
              Save time zone
            </.button>
          </.form_actions>
        </.form>
      </.panel>

      <.panel title="Email" icon="hero-envelope">
        <.form
          for={@email_form}
          id="email_form"
          phx-submit="update_email"
          phx-change="validate_email"
        >
          <.input
            field={@email_form[:email]}
            type="email"
            label="Email"
            autocomplete="username"
            spellcheck="false"
            required
          />
          <.form_actions>
            <.button variant="primary" phx-disable-with="Changing...">Change email</.button>
          </.form_actions>
        </.form>
      </.panel>

      <.panel title="Password" icon="hero-lock-closed">
        <.form
          for={@password_form}
          id="password_form"
          action={~p"/users/update-password"}
          method="post"
          phx-change="validate_password"
          phx-submit="update_password"
          phx-trigger-action={@trigger_submit}
        >
          <input
            name={@password_form[:email].name}
            type="hidden"
            id="hidden_user_email"
            spellcheck="false"
            value={@current_email}
          />
          <.input
            field={@password_form[:password]}
            type="password"
            label="New password"
            autocomplete="new-password"
            spellcheck="false"
            required
          />
          <.input
            field={@password_form[:password_confirmation]}
            type="password"
            label="Confirm new password"
            autocomplete="new-password"
            spellcheck="false"
          />
          <.form_actions>
            <.button variant="primary" phx-disable-with="Saving...">Save password</.button>
          </.form_actions>
        </.form>
      </.panel>
    </Layouts.app>
    """
  end

  @impl true
  def mount(%{"token" => token}, _session, socket) do
    socket =
      case Accounts.update_user_email(socket.assigns.current_scope.user, token) do
        {:ok, _user} ->
          put_flash(socket, :info, "Email changed successfully.")

        {:error, _} ->
          put_flash(socket, :error, "Email change link is invalid or it has expired.")
      end

    {:ok, push_navigate(socket, to: ~p"/users/settings")}
  end

  def mount(_params, _session, socket) do
    user = socket.assigns.current_scope.user
    email_changeset = Accounts.change_user_email(user, %{}, validate_unique: false)
    password_changeset = Accounts.change_user_password(user, %{}, hash_password: false)
    preferences_changeset = Accounts.change_user_preferences(user)

    browser_zone =
      if connected?(socket),
        do: TimeZone.normalize_browser(get_connect_params(socket)["time_zone"])

    socket =
      socket
      |> assign(:page_title, "Settings")
      |> assign(:current_email, user.email)
      |> assign(:browser_zone, browser_zone)
      |> assign(:email_form, to_form(email_changeset))
      |> assign(:password_form, to_form(password_changeset))
      |> assign_preferences_form(preferences_changeset)
      |> assign(:trigger_submit, false)

    {:ok, socket}
  end

  defp assign_preferences_form(socket, changeset) do
    selected = Ecto.Changeset.get_field(changeset, :time_zone)

    assign(socket,
      preferences_form: to_form(changeset),
      selected_time_zone: selected,
      time_zone_options:
        TimeZone.options([
          socket.assigns.browser_zone,
          socket.assigns.current_scope.user.time_zone,
          selected
        ])
    )
  end

  @impl true
  def handle_event("validate_preferences", %{"user" => user_params}, socket) do
    changeset =
      socket.assigns.current_scope.user
      |> Accounts.change_user_preferences(user_params)
      |> Map.put(:action, :validate)

    {:noreply, assign_preferences_form(socket, changeset)}
  end

  def handle_event("use_browser_time_zone", _params, socket) do
    case socket.assigns.browser_zone do
      zone when is_binary(zone) ->
        changeset =
          socket.assigns.current_scope.user
          |> Accounts.change_user_preferences(%{"time_zone" => zone})
          |> Map.put(:action, :validate)

        {:noreply, assign_preferences_form(socket, changeset)}

      nil ->
        {:noreply, socket}
    end
  end

  def handle_event("update_preferences", %{"user" => user_params}, socket) do
    scope = socket.assigns.current_scope
    true = Accounts.sudo_mode?(scope.user)

    case Accounts.update_user_preferences(scope, user_params) do
      {:ok, user} ->
        message =
          if user.time_zone,
            do: "Time zone saved.",
            else: "Time zone cleared; using account default."

        {:noreply,
         socket
         |> assign(:current_scope, %{scope | user: user})
         |> assign_preferences_form(Accounts.change_user_preferences(user))
         |> put_flash(:info, message)}

      {:error, %Ecto.Changeset{} = changeset} ->
        {:noreply, assign_preferences_form(socket, Map.put(changeset, :action, :update))}

      {:error, :unauthorized} ->
        {:noreply, put_flash(socket, :error, "Unable to update preferences.")}
    end
  end

  def handle_event("validate_email", params, socket) do
    %{"user" => user_params} = params

    email_form =
      socket.assigns.current_scope.user
      |> Accounts.change_user_email(user_params, validate_unique: false)
      |> Map.put(:action, :validate)
      |> to_form()

    {:noreply, assign(socket, email_form: email_form)}
  end

  def handle_event("update_email", params, socket) do
    %{"user" => user_params} = params
    user = socket.assigns.current_scope.user
    true = Accounts.sudo_mode?(user)

    case Accounts.change_user_email(user, user_params) do
      %{valid?: true} = changeset ->
        Accounts.deliver_user_update_email_instructions(
          Ecto.Changeset.apply_action!(changeset, :insert),
          user.email,
          &url(~p"/users/settings/confirm-email/#{&1}")
        )

        info = "A link to confirm your email change has been sent to the new address."
        {:noreply, socket |> put_flash(:info, info)}

      changeset ->
        {:noreply, assign(socket, :email_form, to_form(changeset, action: :insert))}
    end
  end

  def handle_event("validate_password", params, socket) do
    %{"user" => user_params} = params

    password_form =
      socket.assigns.current_scope.user
      |> Accounts.change_user_password(user_params, hash_password: false)
      |> Map.put(:action, :validate)
      |> to_form()

    {:noreply, assign(socket, password_form: password_form)}
  end

  def handle_event("update_password", params, socket) do
    %{"user" => user_params} = params
    user = socket.assigns.current_scope.user
    true = Accounts.sudo_mode?(user)

    case Accounts.change_user_password(user, user_params) do
      %{valid?: true} = changeset ->
        {:noreply, assign(socket, trigger_submit: true, password_form: to_form(changeset))}

      changeset ->
        {:noreply, assign(socket, password_form: to_form(changeset, action: :insert))}
    end
  end

  defp time_zone_preview(nil), do: "Using each account's default time zone."
  defp time_zone_preview(""), do: "Using each account's default time zone."

  defp time_zone_preview(zone) when is_binary(zone) do
    if TimeZone.valid?(zone) do
      local = TimeZone.shift(DateTime.utc_now(), zone)

      "Local time: #{Calendar.strftime(local, "%Y-%m-%d %H:%M")} #{local.zone_abbr} (#{TimeZone.offset_label(zone)})"
    else
      "Select a valid IANA time zone."
    end
  end
end
