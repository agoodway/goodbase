defmodule GoodBaseWeb.AccountSettingsLive do
  @moduledoc """
  Account-level settings for the current account, such as its default time
  zone. Requires `account:manage`.
  """
  use GoodBaseWeb, :live_view

  on_mount {GoodBaseWeb.UserAuth, {:require_permission, "account:manage"}}

  alias GoodBase.Accounts
  alias GoodBase.TimeZone

  @impl true
  def mount(_params, _session, socket) do
    browser_zone =
      if connected?(socket),
        do: TimeZone.normalize_browser(get_connect_params(socket)["time_zone"])

    account = socket.assigns.current_account
    changeset = Accounts.change_account_settings(account)

    {:ok,
     socket
     |> assign(
       page_title: "Account settings",
       active_nav: :account_settings,
       breadcrumbs: [%{label: "Settings"}],
       browser_zone: browser_zone
     )
     |> assign_form(changeset)}
  end

  @impl true
  def handle_event("validate", %{"account" => params}, socket) do
    changeset =
      socket.assigns.current_account
      |> Accounts.change_account_settings(params)
      |> Map.put(:action, :validate)

    {:noreply, assign_form(socket, changeset)}
  end

  def handle_event("use_browser_time_zone", _params, socket) do
    case socket.assigns.browser_zone do
      zone when is_binary(zone) ->
        changeset =
          socket.assigns.current_account
          |> Accounts.change_account_settings(%{"time_zone" => zone})
          |> Map.put(:action, :validate)

        {:noreply, assign_form(socket, changeset)}

      nil ->
        {:noreply, socket}
    end
  end

  def handle_event("save", %{"account" => params}, socket) do
    case Accounts.update_account_settings(socket.assigns.current_scope, params) do
      {:ok, account} ->
        scope = %{socket.assigns.current_scope | account: account}

        {:noreply,
         socket
         |> assign(current_account: account, current_scope: scope)
         |> assign_form(Accounts.change_account_settings(account))
         |> put_flash(:info, "Account settings saved.")}

      {:error, %Ecto.Changeset{} = changeset} ->
        {:noreply, assign_form(socket, changeset)}

      {:error, :unauthorized} ->
        {:noreply,
         socket
         |> put_flash(:error, "You are not authorized to change account settings.")
         |> push_navigate(to: ~p"/dashboard/accounts/#{socket.assigns.current_account.slug}")}
    end
  end

  defp assign_form(socket, changeset) do
    selected = Ecto.Changeset.get_field(changeset, :time_zone)

    assign(socket,
      form: to_form(changeset, as: :account),
      selected_time_zone: selected,
      time_zone_options:
        TimeZone.options([
          socket.assigns.browser_zone,
          socket.assigns.current_account.time_zone,
          selected
        ])
    )
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div id="account-settings" class="space-y-6">
      <.header icon="hero-cog-6-tooth">
        Account settings
        <:subtitle>
          Defaults for {@current_account.name} (<code>{@current_account.slug}</code>).
        </:subtitle>
      </.header>

      <.panel id="account-settings-time-zone" title="Time zone" icon="hero-globe-alt">
        <.form
          for={@form}
          id="account-settings-form"
          phx-change="validate"
          phx-submit="save"
          class="space-y-4"
        >
          <.combobox
            field={@form[:time_zone]}
            id="account-time-zone"
            label="Default time zone"
            options={@time_zone_options}
            hint="Used across this account for members who have not set a personal time zone."
          />
          <p id="account-time-zone-preview" class="font-mono text-xs text-muted">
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
            <.button id="save-account-settings" variant="primary" phx-disable-with="Saving...">
              Save settings
            </.button>
          </.form_actions>
        </.form>
      </.panel>
      <GoodBaseWeb.SettingsSections.panels
        config={:account_settings_sections}
        current_scope={@current_scope}
        record={%{account: @current_account}}
      />
    </div>
    """
  end

  defp time_zone_preview(zone) when is_binary(zone) do
    if TimeZone.valid?(zone) do
      local = TimeZone.shift(DateTime.utc_now(), zone)

      "Local time: #{Calendar.strftime(local, "%Y-%m-%d %H:%M")} #{local.zone_abbr} (#{TimeZone.offset_label(zone)})"
    else
      "Select a valid IANA time zone."
    end
  end

  defp time_zone_preview(_other), do: "Select a valid IANA time zone."
  @impl true
  def handle_info({:section_flash, kind, message}, socket)
      when kind in [:info, :error] and is_binary(message),
      do: {:noreply, put_flash(socket, kind, message)}

  def handle_info(:record_updated, socket),
    do:
      {:noreply,
       redirect(socket,
         to: ~p"/dashboard/accounts/#{socket.assigns.current_account.slug}/settings"
       )}

  def handle_info(_message, socket), do: {:noreply, socket}
end
