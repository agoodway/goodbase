defmodule GoodBaseWeb.UserLive.Settings do
  @moduledoc """
  Account settings: change email and password. Requires sudo mode.
  """
  use GoodBaseWeb, :live_view

  on_mount {GoodBaseWeb.UserAuth, :require_sudo_mode}

  alias GoodBase.Accounts
  alias GoodBase.Auth
  alias GoodBase.Mailer
  alias GoodBase.Oauth
  alias GoodBase.Oauth.Grants
  alias GoodBase.Oauth.ScopeCatalog
  alias GoodBase.TimeZone
  alias GoodBaseWeb.Format

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope}>
      <.header>
        Settings
        <:subtitle>
          {if @password_enabled?,
            do: "Manage your preferences, email address, and password.",
            else: "Manage your preferences and email address."}
        </:subtitle>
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
        <.notice :if={not @email_enabled?} id="email-change-unavailable" kind="warning">
          Your email is {@current_email}. You can't change it right now because this site can't
          send the confirmation email.
        </.notice>
        <.form
          :if={@email_enabled?}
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

      <.panel :if={@password_enabled?} title="Password" icon="hero-lock-closed">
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

      <.panel
        :if={@oauth_enabled?}
        id="connected_apps_panel"
        title="Connected apps"
        icon="hero-link"
      >
        <p class="mb-4 text-sm text-muted">
          Applications signed into the API with your account. Revoking one signs it out at once.
        </p>
        <.table
          id="api-grants"
          rows={@api_grants}
          row_id={&"api-grant-#{&1.client_id}"}
          empty={@api_grants == []}
        >
          <:empty_state>
            <.empty_state id="api-grants-empty" icon="hero-link" title="No connected apps">
              Apps you sign into with OAuth show up here.
            </.empty_state>
          </:empty_state>
          <:col :let={grant} label="App"><span class="font-medium">{grant.client_name}</span></:col>
          <:col :let={grant} label="Access">{api_access_label(grant.scopes)}</:col>
          <:col :let={grant} label="Connected">
            <span class="font-mono text-xs">{Format.timestamp(grant.connected_at)}</span>
          </:col>
          <:action :let={grant}>
            <.button
              id={"revoke-api-grant-#{grant.client_id}"}
              type="button"
              variant="ghost"
              size="sm"
              icon="hero-no-symbol-mini"
              phx-click="ask_revoke_api_grant"
              phx-value-id={grant.client_id}
              aria-label={"Revoke #{grant.client_name}"}
            >
              Revoke
            </.button>
          </:action>
        </.table>
      </.panel>

      <.confirm_dialog
        :if={@revoke_grant}
        id="revoke-api-grant"
        title="Revoke access"
        confirm_label="Revoke access"
        on_confirm={JS.push("revoke_api_grant", value: %{id: @revoke_grant.client_id})}
        on_cancel="cancel_revoke_api_grant"
      >
        <strong>{@revoke_grant.client_name}</strong>
        will be signed out and lose API access until you connect it again.
      </.confirm_dialog>
      <GoodBaseWeb.SettingsSections.panels
        config={:user_settings_sections}
        current_scope={@current_scope}
        record={%{user: @current_scope.user}}
      />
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
    oauth_enabled? = Oauth.enabled?()

    browser_zone =
      if connected?(socket),
        do: TimeZone.normalize_browser(get_connect_params(socket)["time_zone"])

    socket =
      socket
      |> assign(:page_title, "Settings")
      |> assign(:current_email, user.email)
      |> assign(:email_enabled?, Mailer.enabled?())
      |> assign(:password_enabled?, Auth.password_enabled?())
      |> assign(:browser_zone, browser_zone)
      |> assign(:email_form, to_form(email_changeset))
      |> assign(:password_form, to_form(password_changeset))
      |> assign_preferences_form(preferences_changeset)
      |> assign(:trigger_submit, false)
      |> assign(:oauth_enabled?, oauth_enabled?)
      |> assign(:api_grants, if(oauth_enabled?, do: Grants.list_api(user), else: []))
      |> assign(:revoke_grant, nil)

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

  def handle_event("update_email", _, socket) when not socket.assigns.email_enabled?,
    do: {:noreply, socket}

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
    if Auth.password_enabled?() do
      %{"user" => user_params} = params

      password_form =
        socket.assigns.current_scope.user
        |> Accounts.change_user_password(user_params, hash_password: false)
        |> Map.put(:action, :validate)
        |> to_form()

      {:noreply, assign(socket, password_form: password_form)}
    else
      {:noreply, put_flash(socket, :error, "Password login is currently disabled.")}
    end
  end

  def handle_event("update_password", params, socket) do
    if Auth.password_enabled?() do
      %{"user" => user_params} = params
      user = socket.assigns.current_scope.user
      true = Accounts.sudo_mode?(user)

      case Accounts.change_user_password(user, user_params) do
        %{valid?: true} = changeset ->
          {:noreply, assign(socket, trigger_submit: true, password_form: to_form(changeset))}

        changeset ->
          {:noreply, assign(socket, password_form: to_form(changeset, action: :insert))}
      end
    else
      {:noreply, put_flash(socket, :error, "Password login is currently disabled.")}
    end
  end

  def handle_event("ask_revoke_api_grant", %{"id" => id}, socket) when is_binary(id) do
    grant = Enum.find(socket.assigns.api_grants, &(&1.client_id == id))
    {:noreply, assign(socket, :revoke_grant, grant)}
  end

  def handle_event("cancel_revoke_api_grant", _params, socket) do
    {:noreply, assign(socket, :revoke_grant, nil)}
  end

  def handle_event("revoke_api_grant", %{"id" => id}, socket) when is_binary(id) do
    scope = socket.assigns.current_scope
    true = Accounts.sudo_mode?(scope.user)
    socket = assign(socket, :revoke_grant, nil)

    case Grants.revoke_api(scope, id) do
      :ok ->
        {:noreply,
         socket
         |> assign(:api_grants, Grants.list_api(scope.user))
         |> put_flash(:info, "Access revoked.")}

      {:error, :not_found} ->
        {:noreply,
         socket
         |> assign(:api_grants, Grants.list_api(scope.user))
         |> put_flash(:error, "App not found.")}
    end
  end

  defp api_access_label(scopes) do
    case Enum.sort(scopes) do
      ["api:read"] -> "Read"
      ["api:write"] -> "Write"
      ["api:read", "api:write"] -> "Read and write"
      [] -> "None"
      other -> Enum.map_join(other, ", ", &Map.get(ScopeCatalog.labels(), &1, &1))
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

  @impl true
  def handle_info({:section_flash, kind, message}, socket)
      when kind in [:info, :error] and is_binary(message),
      do: {:noreply, put_flash(socket, kind, message)}

  def handle_info(:record_updated, socket),
    do: {:noreply, redirect(socket, to: ~p"/users/settings")}

  def handle_info(_message, socket), do: {:noreply, socket}
end
