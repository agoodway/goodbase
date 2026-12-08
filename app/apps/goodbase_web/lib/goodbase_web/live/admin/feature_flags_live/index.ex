defmodule GoodBaseWeb.Admin.FeatureFlagsLive.Index do
  @moduledoc """
  Feature flags for superadmins: create a flag, switch it on or off for
  everyone, delete it. Each flag's page (`FeatureFlagsLive.Show`) lists the
  accounts it is on for.

  A switch applies at once on every node, since `GoodBase.FeatureFlags.enabled?/2`
  reads the database on each check.
  """
  use GoodBaseWeb, :live_view

  alias GoodBase.FeatureFlags

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(page_title: "Feature flags", form: to_form(FeatureFlags.change_flag()))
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

  def handle_event("delete", %{"id" => id}, socket) do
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
      <p class="text-sm text-base-content/70">
        A flag is on for an account when it is on for everyone or the account is on its list.
        Code checks one with <code class="rounded bg-base-200 px-1.5 py-0.5 text-xs">GoodBase.FeatureFlags.enabled?(:name, scope)</code>; a flag that does not exist is off.
      </p>

      <.form
        for={@form}
        id="feature-flag-form"
        phx-change="validate"
        phx-submit="save"
        class="grid gap-x-4 rounded-xl border border-base-300/60 bg-base-100 px-5 pt-4 pb-2 sm:grid-cols-[14rem_1fr_auto_auto] sm:items-start"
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

      <div
        :if={@flags == []}
        id="feature-flags-empty"
        class="rounded-xl border border-base-300/60 bg-base-100 px-4 py-12 text-center text-sm text-base-content/60"
      >
        <.icon name="hero-flag" class="mx-auto mb-2 size-8 text-base-content/30" />
        <p>No feature flags yet.</p>
      </div>

      <div :if={@flags != []} class="overflow-x-auto rounded-xl border border-base-300/60 bg-base-100">
        <.table id="feature-flags" rows={@flags} row_id={&"feature-flag-#{&1.id}"}>
          <:col :let={flag} label="Name">
            <.link
              id={"feature-flag-link-#{flag.id}"}
              navigate={~p"/admin/feature-flags/#{flag.id}"}
              class="font-mono text-sm hover:underline"
            >
              {flag.name}
            </.link>
          </:col>
          <:col :let={flag} label="Description">
            <span class="text-sm text-base-content/70">{flag.description || "—"}</span>
          </:col>
          <:col :let={flag} label="State">
            <label class="inline-flex cursor-pointer items-center gap-2">
              <input
                type="checkbox"
                role="switch"
                id={"feature-flag-switch-#{flag.id}"}
                class="toggle toggle-sm toggle-success"
                checked={flag.enabled}
                aria-label={"#{flag.name} on"}
                phx-click="set_enabled"
                phx-value-id={flag.id}
                phx-value-enabled={to_string(not flag.enabled)}
              />
              <span class={[
                "text-xs font-medium",
                if(flag.enabled, do: "text-success", else: "text-base-content/50")
              ]}>
                {if flag.enabled, do: "On", else: "Off"}
              </span>
            </label>
          </:col>
          <:col :let={flag} label="Accounts">
            <.link
              id={"feature-flag-accounts-#{flag.id}"}
              navigate={~p"/admin/feature-flags/#{flag.id}"}
              class={[
                "text-sm hover:underline",
                if(flag.account_count > 0, do: "text-base-content", else: "text-base-content/50")
              ]}
            >
              {account_count(flag)}
            </.link>
          </:col>
          <:col :let={flag} label="Updated (UTC)">
            <span class="whitespace-nowrap font-mono text-xs tabular-nums">
              {Calendar.strftime(flag.updated_at, "%Y-%m-%d %H:%M")}
            </span>
          </:col>
          <:action :let={flag}>
            <.link
              id={"delete-feature-flag-#{flag.id}"}
              phx-click="delete"
              phx-value-id={flag.id}
              data-confirm={"Delete #{flag.name}? Code that checks it will see it as off."}
              class="inline-flex items-center gap-1.5 text-sm font-normal text-base-content/60 transition-colors hover:text-error"
            >
              <.icon name="hero-trash-mini" class="size-3.5" /> Delete
            </.link>
          </:action>
        </.table>
      </div>
    </Layouts.admin>
    """
  end
end
