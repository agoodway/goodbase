defmodule GoodBaseWeb.Admin.FeatureFlagsLive.Index do
  @moduledoc """
  Feature flags for superadmins: create a flag, switch it on or off globally,
  delete it. Each flag's page (`FeatureFlagsLive.Show`) manages percentage
  rollouts, group rules, per-account overrides, and per-user overrides.

  A switch invalidates `GoodBase.Cache` across nodes via PubSub, so changes
  propagate without waiting for the cache TTL.
  """
  use GoodBaseWeb, :live_view

  alias GoodBase.FeatureFlags
  alias GoodBase.FeatureFlags.{Catalog, Rollout}

  @unauthorized_message "You are not authorized to change feature flags."
  @filter_options [
    {"all", "All"},
    {"configured", "Configured"},
    {"past_sunset", "Past sunset"},
    {"unregistered", "Ad-hoc"}
  ]
  @allowed_filters ~w(all configured past_sunset unregistered)

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(
       page_title: "Feature flags",
       form: to_form(FeatureFlags.change_flag()),
       delete_flag: nil,
       filter: "all"
     )
     |> load_flags()}
  end

  defp load_flags(socket) do
    entries = FeatureFlags.list_catalog_entries()
    catalog_active? = Catalog.configured?()
    {unconfigured_entries, configured_entries} = Enum.split_with(entries, &is_nil(&1.flag))

    socket
    |> assign(
      catalog_active?: catalog_active?,
      unconfigured_entries: unconfigured_entries,
      configured_entries: configured_entries
    )
    |> assign_visible_entries()
  end

  defp assign_visible_entries(%{assigns: %{catalog_active?: false}} = socket) do
    assign(socket, :visible_entries, socket.assigns.configured_entries)
  end

  defp assign_visible_entries(socket) do
    visible = filter_entries(socket.assigns.configured_entries, socket.assigns.filter)
    assign(socket, :visible_entries, visible)
  end

  defp filter_entries(entries, "all"), do: entries

  defp filter_entries(entries, "configured"),
    do: Enum.filter(entries, &(&1.status == :configured))

  defp filter_entries(entries, "past_sunset"),
    do: Enum.filter(entries, &(&1.status == :past_sunset))

  defp filter_entries(entries, "unregistered"),
    do: Enum.filter(entries, &(&1.status == :unregistered))

  @impl true
  def handle_event("validate", %{"flag" => %{} = params}, socket) do
    form = params |> FeatureFlags.change_flag() |> Map.put(:action, :validate) |> to_form()
    {:noreply, assign(socket, :form, form)}
  end

  def handle_event("save", %{"flag" => %{} = params}, socket) do
    case FeatureFlags.create_flag(socket.assigns.current_scope, params) do
      {:ok, flag} ->
        {:noreply,
         socket
         |> assign(:form, to_form(FeatureFlags.change_flag()))
         |> load_flags()
         |> put_flash(:info, "Flag #{flag.name} created.")}

      {:error, :unauthorized} ->
        {:noreply, put_flash(socket, :error, @unauthorized_message)}

      {:error, %Ecto.Changeset{} = changeset} ->
        {:noreply, assign(socket, :form, to_form(changeset))}
    end
  end

  def handle_event("configure_declared", %{"name" => name}, socket) when is_binary(name) do
    with {:ok, definition} <- Catalog.fetch(name),
         {:ok, flag} <-
           FeatureFlags.create_flag(socket.assigns.current_scope, %{
             name: definition.name,
             description: definition.description,
             enabled: false
           }) do
      {:noreply,
       socket
       |> load_flags()
       |> put_flash(:info, "Configured feature flag #{flag.name}.")}
    else
      :error ->
        {:noreply, socket |> load_flags() |> put_flash(:error, "Flag definition not found.")}

      {:error, :unauthorized} ->
        {:noreply, put_flash(socket, :error, @unauthorized_message)}

      {:error, %Ecto.Changeset{}} ->
        {:noreply,
         socket
         |> load_flags()
         |> put_flash(:error, "Could not configure feature flag #{name}.")}
    end
  end

  def handle_event("filter_flags", %{"filter" => filter}, socket)
      when filter in @allowed_filters do
    {:noreply,
     socket
     |> assign(:filter, filter)
     |> assign_visible_entries()}
  end

  # The event names the state to switch to, so a repeated click cannot flip
  # the flag back.
  def handle_event("set_enabled", %{"id" => id, "enabled" => enabled}, socket)
      when enabled in ["true", "false"] do
    with {:ok, flag} <- FeatureFlags.get_flag(id),
         {:ok, _flag} <-
           FeatureFlags.set_enabled(socket.assigns.current_scope, flag, enabled == "true") do
      {:noreply, load_flags(socket)}
    else
      {:error, :unauthorized} ->
        {:noreply, put_flash(socket, :error, @unauthorized_message)}

      _missing ->
        {:noreply, socket |> load_flags() |> put_flash(:error, "Flag not found.")}
    end
  end

  def handle_event("ask_delete", %{"id" => id}, socket) when is_binary(id) do
    flag =
      Enum.find_value(socket.assigns.configured_entries, fn entry ->
        if entry.flag.id == id, do: entry.flag
      end)

    {:noreply, assign(socket, :delete_flag, flag)}
  end

  def handle_event("cancel_delete", _params, socket) do
    {:noreply, assign(socket, :delete_flag, nil)}
  end

  def handle_event("delete", %{"id" => id}, socket) do
    socket = assign(socket, :delete_flag, nil)

    with {:ok, flag} <- FeatureFlags.get_flag(id),
         {:ok, flag} <- FeatureFlags.delete_flag(socket.assigns.current_scope, flag) do
      {:noreply, socket |> load_flags() |> put_flash(:info, "Flag #{flag.name} deleted.")}
    else
      {:error, :unauthorized} ->
        {:noreply, put_flash(socket, :error, @unauthorized_message)}

      _missing ->
        {:noreply, socket |> load_flags() |> put_flash(:error, "Flag not found.")}
    end
  end

  # Forged or malformed events end here.
  def handle_event(_event, _params, socket), do: {:noreply, socket}

  defp targeting_summary(%{enabled: true} = flag) do
    base =
      case flag.account_deny_count do
        0 -> "All"
        1 -> "All except 1 account"
        n -> "All except #{n} accounts"
      end

    [base, count_part(flag.group_count, "group"), count_part(flag.user_count, "user")]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" · ")
  end

  defp targeting_summary(flag) do
    parts =
      [
        rollout_part(flag),
        count_part(flag.group_count, "group"),
        account_override_part(flag.account_allow_count, flag.account_deny_count),
        count_part(flag.user_count, "user")
      ]
      |> Enum.reject(&is_nil/1)

    case parts do
      [] -> "None"
      list -> Enum.join(list, " · ")
    end
  end

  defp rollout_part(%{rollout_type: :none}), do: nil

  defp rollout_part(%{rollout_type: type, rollout_basis_points: bp})
       when type in [:accounts, :users, :time] and is_integer(bp) do
    "#{Rollout.format_percentage(bp)} of #{type}"
  end

  defp rollout_part(_flag), do: nil

  defp count_part(0, _noun), do: nil
  defp count_part(1, noun), do: "1 #{noun}"
  defp count_part(n, noun), do: "#{n} #{noun}s"

  defp account_override_part(0, 0), do: nil
  defp account_override_part(n, 0), do: "#{n} allowed"
  defp account_override_part(0, m), do: "#{m} denied"
  defp account_override_part(n, m), do: "#{n} allowed, #{m} denied"

  @impl true
  def render(assigns) do
    assigns = assign(assigns, :filter_options, @filter_options)

    ~H"""
    <Layouts.admin
      flash={@flash}
      current_scope={@current_scope}
      title="Feature flags"
      active={:feature_flags}
    >
      <p class="text-sm text-muted">
        Flags evaluate in order: user override, account override, group rule (deny wins), global
        state, then percentage rollout. Code checks one with <.tag>GoodBase.FeatureFlags.enabled?(:name, scope)</.tag>; a flag that does not exist is off.
      </p>

      <.panel id="feature-flag-new" title="New flag" icon="hero-plus">
        <.form
          for={@form}
          id="feature-flag-form"
          phx-change="validate"
          phx-submit="save"
          class="grid gap-x-4 sm:grid-cols-[14rem_1fr_auto_auto] sm:items-start"
        >
          <.input field={@form[:name]} label="Name" placeholder="new_checkout" autocomplete="off" />
          <.input field={@form[:description]} label="Description" placeholder="What it switches" />
          <div class="sm:pt-7">
            <.input field={@form[:enabled]} type="checkbox" label="On" />
          </div>
          <div class="mb-2 sm:pt-6">
            <.button id="create-feature-flag" variant="primary" phx-disable-with="Adding...">
              Add flag
            </.button>
          </div>
        </.form>
      </.panel>

      <.unconfigured_panel
        :if={@catalog_active? and @unconfigured_entries != []}
        entries={@unconfigured_entries}
      />

      <div
        :if={@catalog_active?}
        class="flex max-w-full flex-wrap items-center justify-between gap-3 overflow-x-auto"
      >
        <.button_group id="feature-flags-filter" label="Filter feature flags">
          <.button
            :for={{value, label} <- @filter_options}
            id={"feature-flags-filter-#{value}"}
            type="button"
            size="sm"
            variant={if(@filter == value, do: "primary", else: "outline")}
            aria-pressed={to_string(@filter == value)}
            phx-click="filter_flags"
            phx-value-filter={value}
          >
            {label}
          </.button>
        </.button_group>
      </div>

      <.table
        id="feature-flags"
        rows={@visible_entries}
        row_id={&"feature-flag-#{&1.flag.id}"}
        empty={@visible_entries == []}
      >
        <:empty_state>
          <%= if @configured_entries == [] do %>
            <.empty_state id="feature-flags-empty" icon="hero-flag" title="No feature flags yet">
              Add a flag above, then check it in code.
            </.empty_state>
          <% else %>
            <.empty_state
              id="feature-flags-empty"
              icon="hero-flag"
              title="No matching feature flags"
            >
              No configured flags match this filter.
            </.empty_state>
          <% end %>
        </:empty_state>
        <:col :let={entry} label="Name">
          <div class="flex flex-wrap items-center gap-2">
            <.text_link
              id={"feature-flag-link-#{entry.flag.id}"}
              navigate={~p"/admin/feature-flags/#{entry.flag.id}"}
              class="font-mono"
            >
              {entry.flag.name}
            </.text_link>
            <.status_badge
              :if={@catalog_active? and entry.status == :past_sunset}
              id={"feature-flag-past-sunset-#{entry.flag.id}"}
              kind="error"
            >
              Past sunset
            </.status_badge>
            <span
              :if={
                (@catalog_active? and entry.status == :past_sunset and entry.definition) &&
                  entry.definition.sunset_on
              }
              class="font-mono text-xs text-muted"
            >
              {Date.to_iso8601(entry.definition.sunset_on)}
            </span>
            <.tag
              :if={@catalog_active? and entry.status == :unregistered}
              id={"feature-flag-adhoc-#{entry.flag.id}"}
            >
              Ad-hoc
            </.tag>
          </div>
        </:col>
        <:col :let={entry} label="Description">
          <span class="text-muted">{entry.flag.description || "—"}</span>
        </:col>
        <:col :let={entry} label="State">
          <.switch
            id={"feature-flag-switch-#{entry.flag.id}"}
            checked={entry.flag.enabled}
            label={"#{entry.flag.name} on"}
            phx-click="set_enabled"
            phx-value-id={entry.flag.id}
            phx-value-enabled={to_string(not entry.flag.enabled)}
          />
        </:col>
        <:col :let={entry} label="Targeting">
          <.text_link
            id={"feature-flag-accounts-#{entry.flag.id}"}
            navigate={~p"/admin/feature-flags/#{entry.flag.id}"}
          >
            <span class="font-mono text-xs">{targeting_summary(entry.flag)}</span>
          </.text_link>
        </:col>
        <:col :let={entry} label="Updated (UTC)">
          <span class="whitespace-nowrap font-mono text-xs tabular-nums">
            {Calendar.strftime(entry.flag.updated_at, "%Y-%m-%d %H:%M")}
          </span>
        </:col>
        <:action :let={entry}>
          <.button
            id={"delete-feature-flag-#{entry.flag.id}"}
            type="button"
            variant="ghost"
            size="sm"
            icon="hero-trash-mini"
            phx-click="ask_delete"
            phx-value-id={entry.flag.id}
            aria-label={"Delete #{entry.flag.name}"}
          >
            Delete
          </.button>
        </:action>
      </.table>

      <.confirm_dialog
        :if={@delete_flag}
        id="delete-feature-flag"
        title="Delete feature flag"
        confirm_label="Delete flag"
        on_confirm={JS.push("delete", value: %{id: @delete_flag.id})}
        on_cancel="cancel_delete"
      >
        Code that checks <strong>{@delete_flag.name}</strong> will see it as off.
      </.confirm_dialog>
    </Layouts.admin>
    """
  end

  attr :entries, :list, required: true

  defp unconfigured_panel(assigns) do
    ~H"""
    <.panel id="feature-flags-unconfigured" title="Declared in code" icon="hero-code-bracket">
      <ul class="divide-y divide-[var(--line-soft)]">
        <li
          :for={entry <- @entries}
          id={"feature-flag-unconfigured-#{entry.name}"}
          class="flex flex-wrap items-center justify-between gap-3 py-3 first:pt-0 last:pb-0"
        >
          <div class="min-w-0 flex-1 space-y-1">
            <div class="flex flex-wrap items-center gap-2">
              <span class="font-mono text-sm font-medium">{entry.name}</span>
              <.status_badge :if={entry.status == :past_sunset} kind="error">
                Past sunset
              </.status_badge>
              <span :if={entry.definition.owner} class="text-xs text-muted">
                Owner: {entry.definition.owner}
              </span>
              <span
                :if={entry.definition.sunset_on}
                class="font-mono text-xs text-muted"
              >
                Sunset {Date.to_iso8601(entry.definition.sunset_on)}
              </span>
            </div>
            <p :if={entry.definition.description} class="text-sm text-muted">
              {entry.definition.description}
            </p>
          </div>
          <.button
            id={"configure-feature-flag-#{entry.name}"}
            type="button"
            variant="soft"
            size="sm"
            phx-click="configure_declared"
            phx-value-name={entry.name}
            aria-label={"Configure #{entry.name}"}
          >
            Configure
          </.button>
        </li>
      </ul>
    </.panel>
    """
  end
end
