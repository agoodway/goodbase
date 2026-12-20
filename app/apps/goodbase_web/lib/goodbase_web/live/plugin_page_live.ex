defmodule GoodBaseWeb.PluginPageLive do
  @moduledoc "Account page rendered from admitted data and server-bound actions."
  use GoodBaseWeb, :live_view
  alias GoodBaseWeb.{PluginForm, PluginHost}

  @impl true
  def handle_params(%{"plugin_id" => id, "page" => key}, _, socket) do
    {:noreply, load(assign(socket, active_nav: {id, key}))}
  end

  @doc "Reloads authorized data and discards open forms after a membership permission change."
  def permissions_changed(socket), do: load(socket)

  defp load(socket) do
    {id, key} = socket.assigns.active_nav
    scope = socket.assigns.current_scope

    with {:ok, page} <- PluginHost.page(scope, id, key),
         {:ok, %{generation: generation} = data} when generation == page.generation <-
           PluginHost.read(scope, page) do
      editors =
        for action <- page.actions, state = PluginForm.new(action.fields), do: {action, state}

      assign(socket, page: page, page_title: page.title, data: data, editors: editors)
    else
      _ -> unavailable(socket)
    end
  end

  defp unavailable(socket) do
    socket
    |> put_flash(:error, "Plugin page unavailable.")
    |> push_navigate(to: ~p"/dashboard/accounts/#{socket.assigns.current_account.slug}")
  end

  @impl true
  def handle_event("refresh", _, socket), do: {:noreply, load(socket)}

  def handle_event(event, params, socket) when event in ["validate", "save"] do
    %{page: page, editors: editors, current_scope: scope} = socket.assigns

    with false <- Map.has_key?(params, "secret_refs"),
         {:ok, ^page} <- PluginHost.page(scope, page.plugin_id, page.key),
         {action, state} <-
           Enum.find(editors, fn {_, state} -> state.token == params["token"] end),
         {updated, input} <- PluginForm.validate(state, params) do
      if event == "save" and is_map(input) do
        submit(socket, scope, page, action, input)
      else
        {:noreply,
         assign(socket, editors: List.keyreplace(editors, action, 0, {action, updated}))}
      end
    else
      _ -> {:noreply, unavailable(socket)}
    end
  end

  def handle_event(_, _, socket), do: {:noreply, unavailable(socket)}

  defp submit(socket, scope, page, action, input) do
    case PluginHost.write(scope, page, action, input) do
      {:ok, _} ->
        {:noreply, socket |> put_flash(:info, "Action completed.") |> load()}

      {:error, _} ->
        {:noreply,
         socket |> put_flash(:error, "Action unavailable. Review the current page.") |> load()}
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div id="plugin-page" class="min-w-0 space-y-6 [overflow-wrap:anywhere]">
      <.header>
        {@page_title}
        <:actions><.button id="refresh-page" phx-click="refresh">Refresh</.button></:actions>
      </.header>
      <.panel title="Details">
        <dl class="space-y-3">
          <div :for={{label, value} <- @data.details} class="grid gap-1 sm:grid-cols-2">
            <dt class="text-muted">{label}</dt><dd>{display(value)}</dd>
          </div>
        </dl>
        <.empty_state :if={@data.details == [] and @data.rows == []}>
          No results yet. Refresh to check again.
        </.empty_state>
        <.table :if={@data.rows != []} id="plugin-results" rows={@data.rows}>
          <:col :let={row} :for={{key, label} <- @data.columns} label={label}>
            {display(row[key])}
          </:col>
        </.table>
      </.panel>
      <.panel :for={{{action, state}, index} <- Enum.with_index(@editors)} title={action.label}>
        <PluginForm.editor state={state} id={"plugin-action-#{index}"} label={action.label} />
      </.panel>
    </div>
    """
  end

  defp display(true), do: "Yes"
  defp display(false), do: "No"
  defp display(value) when is_binary(value) or is_number(value), do: value
  defp display(_), do: "Unavailable"
end
