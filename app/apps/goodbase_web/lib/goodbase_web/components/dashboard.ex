defmodule GoodBaseWeb.Dashboard do
  @moduledoc """
  Composition API for account layouts. Registered functions receive the page
  assigns, including `inner_content`, and a resolved `dashboard` context.
  """
  use GoodBaseWeb, :html

  alias GoodBase.Accounts.Scope

  @doc "Select the layout and load switchable accounts once per account mount."
  def on_mount(choice, _params, _session, socket) do
    socket =
      Phoenix.LiveView.attach_hook(socket, :plugin_navigation, :handle_info, &binding_changed/2)

    accounts = switchable_accounts(socket.assigns.current_scope)
    {:cont, assign(socket, dashboard_renderer: resolve!(choice), dashboard_accounts: accounts)}
  end

  defp binding_changed({:binding_changed, id, plugin, revision}, socket) do
    if socket.assigns.current_account.id == id do
      socket = assign(socket, :plugin_change, {plugin, revision})

      if socket.view in [
           GoodBaseWeb.PluginPageLive,
           GoodBaseWeb.PluginRulesLive,
           GoodBaseWeb.PluginsLive
         ] do
        {:halt, socket.view.permissions_changed(socket)}
      else
        {:halt, socket}
      end
    else
      {:halt, socket}
    end
  end

  defp binding_changed(_, socket), do: {:cont, socket}

  defp switchable_accounts(scope) do
    user = GoodBaseWeb.Impersonating.base_scope(scope).user
    GoodBase.AccountContext.list_user_accounts(user)
  end

  @doc "Check registry names and available exports before downstream apps join the code path."
  @spec validate_config!() :: :ok
  def validate_config! do
    {layouts, _default} = registry!()

    for {key, {mod, fun}} <- layouts, Code.ensure_loaded?(mod) do
      check_export!(key, mod, fun)
    end

    :ok
  end

  @doc "Resolve the selected layout at mount time, when its module must be available."
  @spec resolve!(atom()) :: {module(), atom()}
  def resolve!(choice) do
    {layouts, default} = registry!()
    key = if is_nil(choice), do: default, else: choice
    {mod, fun} = fetch!(layouts, key)

    unless Code.ensure_loaded?(mod),
      do: raise(ArgumentError, "dashboard layout #{inspect(key)} cannot load #{inspect(mod)}")

    check_export!(key, mod, fun)
    {mod, fun}
  end

  defp check_export!(key, mod, fun) do
    unless function_exported?(mod, fun, 1),
      do:
        raise(ArgumentError, "dashboard layout #{inspect(key)} requires #{inspect(mod)}.#{fun}/1")
  end

  defp registry! do
    entries = Application.get_env(:goodbase_web, :dashboard_layouts, [])

    unless Keyword.keyword?(entries),
      do: raise(ArgumentError, "expected :dashboard_layouts keyword list")

    layouts = Enum.reduce(entries, %{default: {__MODULE__, :default}}, &register!/2)
    default = Application.get_env(:goodbase_web, :dashboard_layout, :default)
    fetch!(layouts, default)
    {layouts, default}
  end

  defp register!({key, value} = entry, layouts) when key not in [nil, true, false] do
    if Map.has_key?(layouts, key),
      do: raise(ArgumentError, "duplicate or reserved dashboard layout #{inspect(key)}")

    case value do
      false ->
        Map.put(layouts, key, false)

      {mod, fun}
      when is_atom(mod) and mod not in [nil, true, false] and is_atom(fun) and
             fun not in [nil, true, false] ->
        Map.put(layouts, key, value)

      _ ->
        invalid_entry!(entry)
    end
  end

  defp register!(entry, _), do: invalid_entry!(entry)

  defp invalid_entry!(entry),
    do: raise(ArgumentError, "invalid :dashboard_layouts entry #{inspect(entry)}")

  defp fetch!(layouts, key) do
    Map.get(layouts, key) ||
      raise ArgumentError, "unknown dashboard layout #{inspect(key)} in :dashboard_layouts"
  end

  @doc "Builds @dashboard from account assigns. Navigation and menu links are filtered for the current scope and resolved against the account slug."
  @spec context(map()) :: map()
  def context(assigns) do
    scope = assigns.current_scope
    account = assigns[:current_account]
    active = assigns[:active_nav]
    member = GoodBaseWeb.PluginHost.member(scope, account)
    menus = GoodBaseWeb.PluginHost.menus(member, account)

    %{
      builtin: assigns[:dashboard_renderer] == {__MODULE__, :default},
      current_scope: scope,
      current_account: account,
      accounts:
        Map.get_lazy(assigns, :dashboard_accounts, fn ->
          if account, do: switchable_accounts(scope), else: []
        end),
      active_nav: active,
      navigation: navigation(scope, account, active, member, menus),
      user_menu: Layouts.user_menu_items(scope, account) ++ Map.get(menus, :user_menu, []),
      admin_path: if(Scope.superadmin?(scope), do: Layouts.admin_home_path()),
      logout_path: ~p"/users/log-out",
      unread_count: assigns[:dashboard_unread] || 0,
      notification_revision: assigns[:dashboard_notification_revision] || 0,
      breadcrumbs: assigns[:breadcrumbs] || [%{label: assigns[:page_title] || "Dashboard"}],
      flash: assigns[:flash] || %{}
    }
  end

  defp navigation(scope, account, active, member, menus) do
    extra =
      case Map.get(menus, :dashboard, []) do
        [] -> []
        links -> [{"plugin:pages", "Plugin pages", links}]
      end

    for {key, label, items} <- Layouts.dashboard_nav_sections(scope, account, member) ++ extra do
      links =
        for {id, item} <- items,
            do:
              {id,
               Keyword.put(
                 item,
                 :active,
                 id == active or (is_tuple(active) and item[:page] == active)
               )}

      {key, label, links}
    end
  end

  @doc "Binds the palette to the current account and places the impersonation exit before custom page content."
  def host(assigns) do
    {mod, fun} = assigns[:dashboard_renderer] || resolve!(nil)

    assigns =
      assign(assigns,
        dashboard: context(Map.put(assigns, :dashboard_renderer, {mod, fun})),
        renderer: Function.capture(mod, fun, 1),
        builtin: {mod, fun} == {__MODULE__, :default}
      )

    ~H"""
    <div
      id="dashboard-layout"
      data-palette-account={@dashboard.current_account && @dashboard.current_account.slug}
      class="contents"
    >
      <div :if={!@builtin && Scope.impersonating?(@current_scope)} class="dashboard-warning">
        <Layouts.impersonation_chip current_scope={@current_scope} />
      </div>
      {@renderer.(assigns)}
    </div>
    """
  end

  @doc "Unstyled layout root. Override messages while retaining connection notices."
  attr :context, :map, required: true
  slot :inner_block, required: true
  slot :messages

  def shell(assigns) do
    ~H"""
    {render_slot(@inner_block)}
    <Layouts.flash_group flash={@context.flash}>
      <:messages :let={flash} :for={message <- @messages}>{render_slot(message, flash)}</:messages>
    </Layouts.flash_group>
    """
  end

  @doc "Use layout: :default to restore the responsive sidebar and constrained main column for a route group."
  def default(assigns) do
    ~H"""
    <.shell context={@dashboard}>
      <div class="flex min-h-screen bg-base-100">
        <.sidebar context={@dashboard} />
        <div class="flex min-w-0 flex-1 flex-col">
          <header class="sticky top-0 z-30 flex h-14 items-center justify-between gap-3 border-b border-base-300/50 bg-base-100 px-4 lg:h-11">
            <div class="flex min-w-0 items-center gap-3">
              <button
                type="button"
                class="-ml-2 rounded-sm p-2 text-base-content hover:bg-base-200 lg:hidden"
                phx-click={Layouts.show_mobile_sidebar()}
                aria-label="Open menu"
              >
                <.icon name="hero-bars-3" class="size-6" />
              </button>
              <.breadcrumbs items={@dashboard.breadcrumbs} />
            </div>
            <.header_actions context={@dashboard} />
          </header>

          <main id="main" tabindex="-1" class="bg-grid flex-1 p-4 lg:p-6">
            <div class="mx-auto max-w-5xl space-y-6">
              {@inner_content}
            </div>
          </main>
        </div>
      </div>
    </.shell>
    """
  end

  @doc "Standard responsive sidebar and backdrop. Open it with Layouts.show_mobile_sidebar/0."
  attr :context, :map, required: true

  def sidebar(assigns) do
    ~H"""
    <aside
      id="sidebar"
      class="sidebar inset-y-0 left-0 z-50 flex w-72 shrink-0 flex-col lg:sticky lg:top-0 lg:h-screen lg:w-60"
      phx-window-keydown={Layouts.hide_mobile_sidebar()}
      phx-key="Escape"
    >
      <Layouts.sidebar_content
        context={@context}
        active_nav={@context.active_nav}
        current_scope={@context.current_scope}
        current_account={@context.current_account}
      />
    </aside>

    <div
      class="sidebar-backdrop fixed inset-0 z-40"
      aria-hidden="true"
      phx-click={Layouts.hide_mobile_sidebar()}
    >
    </div>
    """
  end

  @doc "Reserve header space for the host-owned impersonation warning."
  attr :context, :map, required: true

  def warning_target(assigns) do
    ~H"""
    <span
      :if={Scope.impersonating?(@context.current_scope)}
      class="dashboard-warning-target"
      aria-hidden="true"
    ></span>
    """
  end

  @doc "Includes the warning target, palette trigger, widgets, bell, theme toggle and user menu. Mount once per page."
  attr :context, :map, required: true

  def header_actions(assigns) do
    ~H"""
    <div class="flex shrink-0 items-center gap-3">
      <Layouts.impersonation_chip :if={@context.builtin} current_scope={@context.current_scope} />
      <.warning_target :if={!@context.builtin} context={@context} />
      <Layouts.command_palette_trigger id="dashboard-command-palette-trigger" />
      <.widgets context={@context} />
      <.notifications context={@context} />
      <Layouts.theme_toggle />
      <.user_menu context={@context} />
    </div>
    """
  end

  @doc "Configured top bar contributions."
  attr :context, :map, required: true

  def widgets(assigns) do
    ~H"""
    <Layouts.top_bar_widgets
      current_scope={@context.current_scope}
      current_account={@context.current_account}
    />
    """
  end

  @doc "Use :horizontal for wrapping links or :vertical for labeled sections. Supply a distinct id prefix for each instance."
  attr :context, :map, required: true
  attr :orientation, :atom, default: :vertical, values: [:vertical, :horizontal]
  attr :id, :string, default: "sidebar"

  def navigation(assigns) do
    ~H"""
    <nav
      aria-label="Main"
      class={
        if @orientation == :horizontal,
          do: "flex min-w-0 flex-wrap items-center gap-1",
          else: "relative flex-1 space-y-1 overflow-y-auto px-2 py-1"
      }
    >
      <%= for {section, label, items} <- @context.navigation do %>
        <div
          :if={@orientation == :vertical}
          id={"#{@id}-section-#{dom_key(section)}"}
          class="nav-section-header"
        >
          // {label}
        </div>
        <Layouts.sidebar_nav_item
          :for={{key, item} <- items}
          id={"#{@id}-#{dom_key(key)}"}
          href={item[:href]}
          icon={item[:icon]}
          label={item[:label]}
          active={item[:active]}
        />
      <% end %>
    </nav>
    """
  end

  defp dom_key(key) when is_binary(key), do: "dynamic-" <> Base.url_encode64(key, padding: false)
  defp dom_key(key), do: key |> Atom.to_string() |> String.replace("_", "-")

  @doc "Mount the notification-bell singleton once. It requires an account and respects :show_notification_bell."
  attr :context, :map, required: true

  def notifications(assigns) do
    ~H"""
    <.live_component
      :if={
        @context.current_account &&
          Application.get_env(:goodbase_web, :show_notification_bell, true)
      }
      module={GoodBaseWeb.NotificationBell}
      id="notification-bell"
      current_scope={@context.current_scope}
      count={@context.unread_count}
      revision={@context.notification_revision}
    />
    """
  end

  @doc "Mount the account-switcher singleton once. It respects :show_account_switcher and lists accounts available to the real user."
  attr :context, :map, required: true

  def account_switcher(assigns) do
    ~H"""
    <div
      :if={
        @context.current_account && Application.get_env(:goodbase_web, :show_account_switcher, true)
      }
      class="relative border-t border-base-300/50 p-3"
    >
      <.live_component
        module={GoodBaseWeb.Components.AccountSwitcher}
        id="account-switcher"
        accessible_accounts={@context.accounts}
        current_scope={@context.current_scope}
        current_account={@context.current_account}
      />
    </div>
    """
  end

  @doc "Mount dashboard-account-menu once. It includes eligible admin access, configured :user_menu links and logout."
  attr :context, :map, required: true

  def user_menu(assigns) do
    ~H"""
    <.menu
      id="dashboard-account-menu"
      label="Your account"
      position="end"
      trigger_class="gap-1.5 px-1.5 py-1 font-mono text-xs text-muted hover:text-base-content"
      panel_class="w-52"
    >
      <:trigger>
        <.icon name="hero-user-circle-mini" class="size-4 sm:hidden" />
        <span class="hidden max-w-56 truncate sm:block">{@context.current_scope.user.email}</span>
        <.icon name="hero-chevron-down-micro" class="size-3.5" />
      </:trigger>
      <li
        id="dashboard-user-menu-identity"
        class="truncate px-2.5 py-2 font-mono text-xs text-muted sm:hidden"
      >
        {@context.current_scope.user.email}
      </li>
      <li :if={@context.admin_path}>
        <.link id="dashboard-admin-link" href={@context.admin_path} class="menu-item">
          <.icon name="hero-wrench-screwdriver-mini" class="size-4 text-muted" /> Admin
        </.link>
      </li>
      <li :for={{key, item} <- @context.user_menu}>
        <.link
          id={"dashboard-#{dom_key(key)}-link"}
          navigate={item[:href]}
          class="menu-item"
        >
          <.icon name={item[:icon]} class="size-4 text-muted" /> {item[:label]}
        </.link>
      </li>
      <li>
        <.link href={@context.logout_path} method="delete" class="menu-item">
          <.icon name="hero-arrow-right-start-on-rectangle-mini" class="size-4 text-muted" /> Log out
        </.link>
      </li>
    </.menu>
    """
  end

  @doc "Places :sidebar_header contributions in registration order with the current scope and account."
  attr :context, :map, required: true

  def sidebar_header(assigns) do
    ~H"""
    <Layouts.configured_slot
      config={:sidebar_header}
      current_scope={@context.current_scope}
      current_account={@context.current_account}
    />
    """
  end

  @doc "Places :sidebar_footer contributions in registration order with the current scope and account."
  attr :context, :map, required: true

  def sidebar_footer(assigns) do
    ~H"""
    <Layouts.configured_slot
      config={:sidebar_footer}
      current_scope={@context.current_scope}
      current_account={@context.current_account}
    />
    """
  end
end
