defmodule GoodBaseWeb.PluginsLive do
  @moduledoc "Installed plugins and revision-bound account configuration."
  use GoodBaseWeb, :live_view
  on_mount {GoodBaseWeb.UserAuth, :refuse_while_impersonating}
  on_mount {GoodBaseWeb.UserAuth, {:require_permission, "plugins:view"}}
  alias GoodBaseWeb.{PluginForm, PluginHost}

  @impl true
  def handle_params(params, _, socket) do
    {:noreply,
     socket
     |> assign(
       active_nav: :plugins,
       page_title: "Plugins",
       plugin_id: if(socket.assigns.live_action == :show, do: params["plugin_id"])
     )
     |> load()}
  end

  @doc "Reloads authorized data and discards open forms after a membership permission change."
  def permissions_changed(socket), do: load(socket)

  defp load(socket) do
    socket = assign(socket, plugin: nil, editor: nil, confirming: false, plugins: nil)

    case socket.assigns.plugin_id do
      nil ->
        case PluginHost.list(socket.assigns.current_scope) do
          {:ok, plugins} -> assign(socket, plugins: plugins)
          _ -> socket
        end

      id ->
        case fetch(socket, id) do
          {:ok, plugin} -> assign(socket, plugin: projection(plugin), editor: editor(plugin))
          _ -> socket
        end
    end
  end

  defp fetch(socket, id) do
    if PluginHost.segment?(id),
      do: PluginHost.get(socket.assigns.current_scope, id),
      else: {:error, :invalid}
  end

  defp projection(plugin) do
    slots =
      Enum.map(plugin.secrets, fn slot ->
        if is_list(slot[:choices]) do
          %{
            slot
            | choices:
                Enum.map(slot.choices, fn {label, version} ->
                  {label, :crypto.hash(:sha256, :erlang.term_to_binary(version))}
                end)
          }
        else
          slot
        end
      end)

    fields = if PluginForm.supported?(plugin.fields), do: plugin.fields, else: []
    %{plugin | secrets: slots, fields: fields}
  end

  defp comparable(plugin),
    do:
      Map.drop(plugin, [
        :pending,
        :health,
        :deliveries,
        :last_failure,
        :failed_at,
        :workers,
        :affected_workers,
        :reconciliation,
        :blockers
      ])

  defp editor(plugin) do
    if plugin.manage and plugin.ready and Enum.all?(plugin.secrets, &is_list(&1[:choices])) do
      PluginForm.new(plugin.fields)
    end
  end

  @impl true
  def handle_event("refresh", _, socket), do: {:noreply, load(socket)}

  def handle_event(event, params, socket) do
    with %{id: id, revision: revision} = previous <- socket.assigns.plugin,
         {:ok, %{id: ^id, revision: ^revision, manage: true} = plugin} <- fetch(socket, id),
         true <- comparable(previous) == comparable(projection(plugin)) do
      {:noreply, change(event, params, plugin, socket)}
    else
      _ -> {:noreply, conflict(socket)}
    end
  end

  defp change(event, _, %{disable: false}, socket) when event in ["ask", "disable"],
    do: conflict(socket)

  defp change("ask", _, %{enabled: true} = plugin, socket),
    do: assign(socket, confirming: true, plugin: projection(plugin))

  defp change("cancel", _, _, socket), do: assign(socket, confirming: false)

  defp change("disable", _, %{enabled: true} = plugin, %{assigns: %{confirming: true}} = socket) do
    finish(socket, PluginHost.disable(socket.assigns.current_scope, plugin))
  end

  defp change(event, params, plugin, socket) when event in ["validate", "save"] do
    with true <- PluginForm.supported?(plugin.fields),
         {:ok, capabilities} <- selected(plugin, params),
         {editor, values} <-
           PluginForm.validate(socket.assigns.editor, Map.delete(params, "capabilities")),
         {:ok, refs} <- references(plugin.secrets, Map.get(params, "secret_refs", %{})) do
      editor = Map.merge(editor, %{selected: capabilities, references: params["secret_refs"]})
      socket = assign(socket, editor: editor)

      if event == "save" and is_map(values) do
        attrs = %{
          contract_id: plugin.contract_id,
          settings_version: plugin.settings_version,
          capabilities: capabilities,
          settings: values,
          secret_refs: refs
        }

        finish(socket, PluginHost.save(socket.assigns.current_scope, plugin, attrs))
      else
        socket
      end
    else
      _ -> conflict(socket)
    end
  end

  defp change(_, _, _, socket), do: conflict(socket)

  defp selected(plugin, %{"capabilities" => values}) when is_list(values) do
    values = List.delete(values, "")
    if values -- Map.get(plugin, :available_capabilities, []) == [], do: {:ok, values}
  end

  defp selected(_, %{"capabilities" => _}), do: :invalid
  defp selected(plugin, _), do: {:ok, plugin.capabilities}

  defp capability_options(plugin) do
    Enum.with_index(Map.get(plugin, :available_capabilities, []), fn key, index ->
      %{id: "plugin-cap-#{index}", label: key, value: key}
    end)
  end

  defp references(slots, params) when is_map(params) do
    keys = Enum.map(slots, & &1.key)

    if Map.keys(params) -- keys == [] do
      Enum.reduce_while(slots, {:ok, %{}}, &reference(&1, &2, params))
    else
      :invalid
    end
  end

  defp references(_, _), do: :invalid

  defp reference(slot, {:ok, refs}, params) do
    case choice(slot, Map.get(params, slot.key, "keep")) do
      nil -> {:halt, :invalid}
      value -> {:cont, {:ok, Map.put(refs, slot.key, value)}}
    end
  end

  defp choice(_, "keep"), do: :keep
  defp choice(%{required: false}, "clear"), do: :clear

  defp choice(slot, index) do
    Enum.find_value(Enum.with_index(slot.choices), fn {{_, version}, i} ->
      if to_string(i) == index, do: {:replace, version}
    end)
  end

  defp options(slot) do
    keep = if slot.present, do: "Keep existing", else: "Not set"
    clear = if slot.required, do: [], else: [{"Remove", "clear"}]
    [{keep, "keep"}] ++ clear ++ Enum.with_index(slot.choices, fn {label, _}, i -> {label, i} end)
  end

  defp finish(socket, {:ok, _}), do: socket |> put_flash(:info, "Plugin saved.") |> load()

  defp finish(socket, {:error, %{path: [group, key]}})
       when group in ["settings", "secret_refs"] do
    case socket.assigns.editor do
      nil ->
        socket

      editor ->
        message =
          if group == "settings",
            do: "Check this setting and try again.",
            else: "Choose an available credential."

        assign(socket, editor: %{editor | errors: %{{group, key} => [message]}})
    end
  end

  defp finish(socket, _), do: conflict(socket)

  defp conflict(socket),
    do:
      socket
      |> put_flash(
        :error,
        "Could not confirm this change. Review the current settings and access."
      )
      |> load()

  @impl true
  def render(assigns) do
    ~H"""
    <div id="plugins" class="min-w-0 space-y-6 [overflow-wrap:anywhere]">
      <.header icon="hero-puzzle-piece">
        Plugins
        <:subtitle>{@current_account.name}</:subtitle>
        <:actions>
          <.button
            :if={@plugin_id}
            navigate={~p"/dashboard/accounts/#{@current_account.slug}/plugins"}
          >All plugins</.button>
          <.button id="refresh-plugins" phx-click="refresh">Refresh</.button>
        </:actions>
      </.header>
      <.empty_state :if={!@plugins and !@plugin}>
        Plugin information unavailable. Check your access or refresh.
      </.empty_state>
      <.empty_state :if={@plugins == []}>
        No plugins installed. Contact your deployment administrator to add a package.
      </.empty_state>
      <.table :if={@plugins not in [nil, []]} id="installed-plugins" rows={@plugins}>
        <:col :let={p} label="Plugin">{p.name}</:col>
        <:col :let={p} label="Version">{p.version}</:col>
        <:col :let={p} label="State">
          <.status_badge>{state(p)}</.status_badge>
        </:col>
        <:col :let={p} label="Health">{p.health}</:col>
        <:action :let={p}>
          <.button
            :if={PluginHost.segment?(p.id)}
            navigate={~p"/dashboard/accounts/#{@current_account.slug}/plugins/#{p.id}"}
          >Inspect {p.name}</.button>
        </:action>
      </.table>
      <%= if @plugin do %>
        <.panel title={@plugin.name}>
          <.status_badge>{state(@plugin)}</.status_badge>
          <.status_badge :if={@plugin.pending}>Reconciliation pending</.status_badge>
          <dl id="plugin-diagnostics" class="mt-4 space-y-3">
            <div :for={{label, value} <- diagnostics(@plugin)} class="grid gap-1 sm:grid-cols-2">
              <dt class="text-muted">{label}</dt><dd class={
                if label in ["Generation", "Failure time"], do: "font-mono"
              }>
                {value}
              </dd>
            </div>
            <div :for={field <- @plugin.fields} :if={!@editor} class="grid gap-1 sm:grid-cols-2">
              <dt class="text-muted">{field.label}</dt><dd>{setting(field)}</dd>
            </div>
            <div :for={slot <- @plugin.secrets} class="grid gap-1 sm:grid-cols-2">
              <dt class="text-muted">{slot.label}</dt><dd>
                {if slot.present, do: "Present", else: "Not set"}
              </dd>
            </div>
          </dl>
        </.panel>
        <.panel :if={@editor} title="Configuration">
          <PluginForm.editor
            state={@editor}
            id="plugin-config"
            label={if @plugin.enabled, do: "Save settings", else: "Enable plugin"}
          >
            <.choice_group
              :if={Map.get(@plugin, :available_capabilities, []) != []}
              id="plugin-capabilities"
              name="capabilities[]"
              legend="Capabilities"
              options={capability_options(@plugin)}
              selected={Map.get(@editor, :selected, @plugin.capabilities)}
              allow_empty
            />
            <.input
              :for={slot <- @plugin.secrets}
              type="select"
              id={"secret-#{slot.key}"}
              name={"secret_refs[#{slot.key}]"}
              label={slot.label}
              value={get_in(@editor, [:references, slot.key]) || "keep"}
              options={options(slot)}
              errors={Map.get(@editor.errors, {"secret_refs", slot.key}, [])}
            />
          </PluginForm.editor>
        </.panel>
        <p :if={@plugin.manage and !@editor}>
          Configuration unavailable. Ask an administrator to check requirements and supported fields.
        </p>
        <.button
          :if={Map.get(@plugin, :disable, @plugin.manage) and @plugin.enabled}
          id="disable-plugin"
          variant="danger"
          phx-click="ask"
        >Disable plugin</.button>
        <.confirm_dialog
          :if={@confirming}
          id="disable-dialog"
          title="Disable plugin?"
          confirm_label="Disable plugin"
          on_cancel="cancel"
          on_confirm="disable"
        >
          <p tabindex="0" class="[overflow-wrap:anywhere]">
            Disable {@plugin.name} for {@current_account.name}? Data is retained. In-flight effects may finish.
          </p>
          <div id="disable-impact" class="mt-3 space-y-2 [overflow-wrap:anywhere]">
            <p>Revision {@plugin.revision}</p>
            <p>Affected workers: {summary(Map.get(@plugin, :affected_workers, @plugin.workers))}</p>
            <p>Affected rules: {summary(@plugin.rules)}</p>
            <p :if={@plugin[:disable_impact]}>{@plugin.disable_impact}</p>
            <p>Re-enabling creates a new generation. Review and rebind suspended rules.</p>
          </div>
        </.confirm_dialog>
      <% end %>
    </div>
    """
  end

  defp setting(field) do
    case Map.get(field, :value, field[:default]) do
      nil -> "Not set"
      value -> to_string(value)
    end
  end

  defp state(%{host_managed: true}), do: "Host-managed"
  defp state(%{enabled: true}), do: "Enabled"
  defp state(_), do: "Disabled"

  defp diagnostics(p) do
    [
      {"Plugin ID", p.id},
      {"Admitted version", p.version},
      {"Health", p.health},
      {"Generation", p.generation},
      {"Revision", p.revision},
      {"Requested permissions", p.permissions},
      {"Capabilities", p.capabilities},
      {"Operations", p.operations},
      {"Affected hooks", p.hooks},
      {"Reconciliation", p[:reconciliation]},
      {"Workers", p.workers},
      {"Affected rules", p.rules},
      {"Requirements and next steps", p.blockers},
      {"Delivery counts", p.deliveries},
      {"Last failure", p.last_failure},
      {"Failure time", p.failed_at}
    ]
    |> Enum.map(fn {key, value} -> {key, summary(value)} end)
  end

  defp summary(nil), do: "Unavailable"
  defp summary([]), do: "None"
  defp summary(items) when is_list(items), do: Enum.join(items, ", ")
  defp summary(value), do: value
end
