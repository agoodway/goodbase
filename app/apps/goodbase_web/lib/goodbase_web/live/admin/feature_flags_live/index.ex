defmodule GoodBaseWeb.Admin.FeatureFlagsLive.Index do
  @moduledoc """
  Feature flags for superadmins: create a flag, switch it on or off for
  everyone, delete it. Each flag's page (`FeatureFlagsLive.Show`) lists the
  accounts it is on for.

  A switch invalidates `GoodBase.Cache` across nodes via PubSub, so changes
  propagate without waiting for the cache TTL.
  """
  use GoodBaseWeb, :live_view

  alias GoodBase.FeatureFlags

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(
       page_title: "Feature flags",
       form: to_form(FeatureFlags.change_flag()),
       delete_flag: nil
     )
     |> load_flags()}
  end

  defp load_flags(socket), do: assign(socket, :flags, FeatureFlags.list_flags())

  @impl true
  def handle_event("validate", %{"flag" => %{} = params}, socket) do
    form = params |> FeatureFlags.change_flag() |> Map.put(:action, :validate) |> to_form()
    {:noreply, assign(socket, :form, form)}
  end

  def handle_event("save", %{"flag" => %{} = params}, socket) do
    case FeatureFlags.create_flag(params) do
      {:ok, flag} ->
        {:noreply,
         socket
         |> assign(:form, to_form(FeatureFlags.change_flag()))
         |> load_flags()
         |> put_flash(:info, "Flag #{flag.name} created.")}

      {:error, changeset} ->
        {:noreply, assign(socket, :form, to_form(changeset))}
    end
  end

  # The event names the state to switch to, so a repeated click cannot flip
  # the flag back.
  def handle_event("set_enabled", %{"id" => id, "enabled" => enabled}, socket)
      when enabled in ["true", "false"] do
    with {:ok, flag} <- FeatureFlags.get_flag(id),
         {:ok, _flag} <- FeatureFlags.set_enabled(flag, enabled == "true") do
      {:noreply, load_flags(socket)}
    else
      _missing -> {:noreply, socket |> load_flags() |> put_flash(:error, "Flag not found.")}
    end
  end

  def handle_event("ask_delete", %{"id" => id}, socket) when is_binary(id) do
    {:noreply, assign(socket, :delete_flag, Enum.find(socket.assigns.flags, &(&1.id == id)))}
  end

  def handle_event("cancel_delete", _params, socket) do
    {:noreply, assign(socket, :delete_flag, nil)}
  end

  def handle_event("delete", %{"id" => id}, socket) do
    socket = assign(socket, :delete_flag, nil)

    with {:ok, flag} <- FeatureFlags.get_flag(id),
         {:ok, flag} <- FeatureFlags.delete_flag(flag) do
      {:noreply, socket |> load_flags() |> put_flash(:info, "Flag #{flag.name} deleted.")}
    else
      _missing -> {:noreply, socket |> load_flags() |> put_flash(:error, "Flag not found.")}
    end
  end

  # Forged or malformed events end here.
  def handle_event(_event, _params, socket), do: {:noreply, socket}

  # When the flag is on globally its list changes nothing, so the count says so.
  defp account_count(%{enabled: true}), do: "All"
  defp account_count(%{account_count: 0}), do: "None"
  defp account_count(%{account_count: 1}), do: "1 account"
  defp account_count(%{account_count: n}), do: "#{n} accounts"

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.admin
      flash={@flash}
      current_scope={@current_scope}
      title="Feature flags"
      active={:feature_flags}
    >
      <p class="text-sm text-muted">
        A flag is on for an account when it is on for everyone or the account is on its list.
        Code checks one with <.tag>GoodBase.FeatureFlags.enabled?(:name, scope)</.tag>; a flag that does not exist is off.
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

      <.table
        id="feature-flags"
        rows={@flags}
        row_id={&"feature-flag-#{&1.id}"}
        empty={@flags == []}
      >
        <:empty_state>
          <.empty_state id="feature-flags-empty" icon="hero-flag" title="No feature flags yet">
            Add a flag above, then check it in code.
          </.empty_state>
        </:empty_state>
        <:col :let={flag} label="Name">
          <.text_link
            id={"feature-flag-link-#{flag.id}"}
            navigate={~p"/admin/feature-flags/#{flag.id}"}
            class="font-mono"
          >
            {flag.name}
          </.text_link>
        </:col>
        <:col :let={flag} label="Description">
          <span class="text-muted">{flag.description || "—"}</span>
        </:col>
        <:col :let={flag} label="State">
          <.switch
            id={"feature-flag-switch-#{flag.id}"}
            checked={flag.enabled}
            label={"#{flag.name} on"}
            phx-click="set_enabled"
            phx-value-id={flag.id}
            phx-value-enabled={to_string(not flag.enabled)}
          />
        </:col>
        <:col :let={flag} label="Accounts">
          <.text_link
            id={"feature-flag-accounts-#{flag.id}"}
            navigate={~p"/admin/feature-flags/#{flag.id}"}
          >
            {account_count(flag)}
          </.text_link>
        </:col>
        <:col :let={flag} label="Updated (UTC)">
          <span class="whitespace-nowrap font-mono text-xs tabular-nums">
            {Calendar.strftime(flag.updated_at, "%Y-%m-%d %H:%M")}
          </span>
        </:col>
        <:action :let={flag}>
          <.button
            id={"delete-feature-flag-#{flag.id}"}
            type="button"
            variant="ghost"
            size="sm"
            icon="hero-trash-mini"
            phx-click="ask_delete"
            phx-value-id={flag.id}
            aria-label={"Delete #{flag.name}"}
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
end
