defmodule GoodBaseWeb.AccountProfileLive.Index do
  @moduledoc "Dashboard-only view of the current account’s effective limits and settings."
  use GoodBaseWeb, :live_view
  alias GoodBase.AccountProfiles
  alias GoodBase.AccountProfiles.Query
  alias GoodBaseWeb.Admin.AccountProfilesLive.Spending

  @impl true
  def mount(_, _, socket) do
    {:ok,
     assign(socket,
       page_title: "Account profile",
       active_nav: :account_profile,
       breadcrumbs: [%{label: "Account profile"}]
     )}
  end

  @impl true
  def handle_params(params, _, socket) do
    page =
      case Integer.parse(params["page"] || "1") do
        {n, ""} when n > 0 and n < 1_000_000 -> n
        _ -> 1
      end

    scope = socket.assigns.current_scope

    {:noreply,
     assign(socket,
       page: page,
       spending: Spending.load(scope, %{"account_id" => scope.account.id}, 1, false),
       usage: read(scope, "read_usage", page),
       settings: read(scope, "read_effective_profile", page),
       history: read(scope, "read_usage_history", page),
       expirations: read(scope, "list_visible_expirations", page)
     )
     |> Spending.schedule()}
  end

  @impl true
  def handle_event(
        event,
        %{"step" => step},
        %{assigns: %{spending: %{} = data}} = socket
      )
      when event in ["spending-month", "spending-page"] and step in ["1", "-1"] do
    {page, offset} = Spending.navigate(data, event, String.to_integer(step))
    {:noreply, refresh(socket, page, offset)}
  end

  def handle_event(_, _, socket), do: {:noreply, socket}

  @impl true
  def handle_info(
        {:timeout, ref, :refresh_spending},
        %{assigns: %{spending_timer: ref, spending: data}} = socket
      ),
      do: {:noreply, refresh(socket, data.page, data.offset)}

  def handle_info({:timeout, _, :refresh_spending}, socket), do: {:noreply, socket}

  defp refresh(socket, page, offset) do
    scope = socket.assigns.current_scope
    data = Spending.load(scope, %{"account_id" => scope.account.id}, page, false, offset)
    socket |> assign(:spending, data) |> Spending.schedule()
  end

  defp read(scope, action, page) do
    case AccountProfiles.query(scope, %Query{action: action, page: page}) do
      {:ok, result} -> result
      _ -> raise GoodBaseWeb.NotFoundError
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <.header>
      Account profile
      <:subtitle>Effective access and usage for {@current_account.name}. Times are in UTC.</:subtitle>
    </.header>
    <.panel title="Usage">
      <.table id="profile-usage" rows={@usage.items} empty={@usage.items == []}>
        <:col :let={row} label="Meter">{row.label}</:col>
        <:col :let={row} label="Used">{row.current} / {row.limit}</:col>
        <:col :let={row} label="Reserved">{row.reserved}</:col>
        <:col :let={row} label="Remaining">{row.remaining}</:col>
        <:col :let={row} label="Resets">{row.reset || "No reset"}</:col>
        <:empty_state>No usage meters on this page.</:empty_state>
      </.table>
    </.panel>
    <.panel :if={@expirations.total > 0} title="Upcoming expirations">
      <.table id="profile-expirations" rows={@expirations.items}>
        <:col :let={row} label="Setting">{row.key}</:col>
        <:col :let={row} label="Expires">{row.expires_at}</:col>
      </.table>
    </.panel>
    <Spending.panel_view :if={@spending} data={@spending} />
    <.panel title="Access and settings">
      <.table id="profile-settings" rows={@settings.items}>
        <:col :let={row} label="Setting"><span class="break-all">{row.label}</span></:col>
        <:col :let={row} label="Key"><code class="break-all">{row.key}</code></:col>
        <:col :let={row} label="Effective value">{Jason.encode!(row.value)}</:col>
      </.table>
    </.panel>
    <.panel :if={@history.total > 0} title="Usage history">
      <.table id="profile-history" rows={@history.items}>
        <:col :let={row} label="Meter">{row.key}</:col>
        <:col :let={row} label="Period start">{row.period}</:col>
        <:col :let={row} label="Used">{row.current}</:col>
      </.table>
    </.panel>
    <.button
      :if={@page > 1}
      patch={~p"/dashboard/accounts/#{@current_account.slug}/profile?page=#{@page - 1}"}
    >Previous</.button>
    <.button
      :if={Enum.any?([@settings, @usage, @history, @expirations], &(&1.total > @page * 50))}
      patch={~p"/dashboard/accounts/#{@current_account.slug}/profile?page=#{@page + 1}"}
    >Next</.button>
    """
  end
end
