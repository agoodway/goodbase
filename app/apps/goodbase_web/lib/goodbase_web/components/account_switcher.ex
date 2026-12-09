defmodule GoodBaseWeb.Components.AccountSwitcher do
  @moduledoc """
  Account identity and switching at the foot of the dashboard sidebar.

  Accounts are plain links, not live navigation, so the request passes through
  `GoodBaseWeb.Plugs.LoadAccount` and the session remembers the chosen account.
  During an account impersonation it lists the impersonator's own accounts,
  since the target acts only inside one account.
  """
  use GoodBaseWeb, :live_component

  alias GoodBase.AccountContext

  @impl true
  def render(assigns) do
    ~H"""
    <div id={@id}>
      <div :if={!@multiple_accounts?} class="flex items-center gap-2.5 px-2.5 py-2">
        <.account_identity account={@current_account} />
      </div>

      <.menu
        :if={@multiple_accounts?}
        label="Switch account"
        position="top"
        class="w-full"
        trigger_class="w-full gap-2.5 px-2.5 py-2"
        panel_class="z-20 mb-1 w-full"
      >
        <:trigger>
          <.account_identity account={@current_account} />
          <.icon name="hero-chevron-up-down-mini" class="size-4 shrink-0 text-muted" />
        </:trigger>
        <li :for={account <- @accessible_accounts} id={"#{@id}-#{account.id}"}>
          <.link
            href={~p"/dashboard/accounts/#{account.slug}"}
            class="menu-item"
            aria-current={account.id == @current_account.id && "true"}
          >
            <span class="min-w-0 flex-1 truncate">{account.name}</span>
            <.icon
              :if={account.id == @current_account.id}
              name="hero-check-mini"
              class="size-4 shrink-0 text-primary"
            />
          </.link>
        </li>
      </.menu>
    </div>
    """
  end

  attr :account, :map, required: true

  defp account_identity(assigns) do
    ~H"""
    <div
      aria-hidden="true"
      class="flex size-7 shrink-0 items-center justify-center rounded-sm border border-primary/25 bg-primary/15 font-mono text-xs font-bold text-primary"
    >
      {@account.name |> String.first() |> String.upcase()}
    </div>
    <div class="min-w-0 flex-1 truncate text-left text-sm font-medium">{@account.name}</div>
    """
  end

  @impl true
  def update(assigns, socket) do
    socket = assign(socket, assigns)

    if Map.has_key?(socket.assigns, :accessible_accounts) do
      {:ok, socket}
    else
      user = GoodBaseWeb.Impersonating.base_scope(assigns.current_scope).user
      accessible_accounts = AccountContext.list_user_accounts(user)

      {:ok,
       socket
       |> assign(:accessible_accounts, accessible_accounts)
       |> assign(:multiple_accounts?, match?([_, _ | _], accessible_accounts))}
    end
  end
end
