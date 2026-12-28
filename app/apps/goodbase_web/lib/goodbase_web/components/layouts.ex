defmodule GoodBaseWeb.Layouts do
  @moduledoc """
  Layouts and related functionality used by the application.
  """
  use GoodBaseWeb, :html

  alias GoodBase.Accounts.Scope
  alias GoodBaseWeb.CommandPalette

  # Embed all files in layouts/* within this module.
  # The default root.html.heex file contains the HTML
  # skeleton of your application, namely HTML headers
  # and other static content.
  embed_templates "layouts/*"

  @doc """
  Renders the public layout: one content column on the grid background,
  `max-w-2xl` by default. The site-wide top bar above it is in
  `root.html.heex`; dashboard pages use the `dashboard` layout instead.

  ## Examples

      <Layouts.app flash={@flash}>
        <h1>Content</h1>
      </Layouts.app>

  """
  attr :flash, :map, required: true, doc: "the map of flash messages"

  attr :current_scope, :map,
    default: nil,
    doc: "the current [scope](https://phoenix.hexdocs.pm/scopes.html)"

  attr :wide, :boolean,
    default: false,
    doc: "widens the content column, for pages that hold a table"

  slot :inner_block, required: true

  def app(assigns) do
    ~H"""
    <main
      id="main"
      tabindex="-1"
      class="bg-grid min-h-[calc(100vh-3.5rem)] px-4 py-8 sm:px-6 sm:py-12 lg:px-8"
    >
      <div class={["mx-auto space-y-4", if(@wide, do: "max-w-5xl", else: "max-w-2xl")]}>
        {render_slot(@inner_block)}
      </div>
    </main>

    <.flash_group flash={@flash} />
    """
  end

  @doc """
  Renders the admin layout: a top nav, the page title and the content.

  Nav entries come from `config :goodbase_web, :admin_nav`, a keyword list
  whose entries are either dropdown groups (`key: [label: "...", items: [...]]`)
  or direct links (`key: [label: "...", path: "..."]`). Keyword config
  deep-merges, so a user app can add an item to an existing group, add a new
  group or top-level link, and pass its item key as `active` on its pages.
  `key: false` removes an item or a group.

  ## Examples

      <Layouts.admin flash={@flash} current_scope={@current_scope} title="Debug log" active={:debug_log}>
        <:actions><.link navigate={~p"/admin/debug-log"}>All entries</.link></:actions>
        <p>Content</p>
      </Layouts.admin>

  """
  attr :flash, :map, required: true, doc: "the map of flash messages"
  attr :current_scope, :map, required: true, doc: "the signed-in superadmin's scope"
  attr :title, :string, required: true, doc: "the page title, shown below the nav"
  attr :active, :atom, default: nil, doc: "the key of the current nav item"

  slot :actions, doc: "links or buttons shown beside the title"
  slot :inner_block, required: true

  def admin(assigns) do
    entries = admin_nav_entries()
    home = admin_home_path() || ~p"/dashboard"

    assigns =
      assign(assigns,
        nav_entries: entries,
        home: home,
        email: assigns.current_scope.user.email,
        # Counted once per mount by `GoodBaseWeb.Admin.SetupLive.on_mount(:banner, ...)`.
        setup_pending: Map.get(assigns.current_scope.assigns, :setup_pending, 0)
      )

    ~H"""
    <div class="min-h-screen bg-base-100">
      <nav id="admin-nav" aria-label="Admin" class="border-b border-base-300 bg-base-200">
        <div class="mx-auto max-w-7xl px-4 sm:px-6 lg:px-8">
          <div class="flex min-h-14 items-center justify-between gap-4 py-2">
            <div class="flex min-w-0 items-center gap-8">
              <.link href={@home} class="flex shrink-0 items-center gap-3">
                <.brand_mark />
                <span class="flex flex-col">
                  <span class="text-sm font-semibold tracking-tight">{GoodBaseWeb.Brand.name()}</span>
                  <span class="font-mono text-[10px] uppercase tracking-wider text-muted">
                    Admin
                  </span>
                </span>
              </.link>
              <%!-- Items wrap onto another row when they outgrow this one, so
                   none hides under the actions or out of sight. --%>
              <div class="hidden min-w-0 flex-wrap items-center gap-1 md:flex">
                <%= for entry <- @nav_entries do %>
                  <%= case entry do %>
                    <% {:link, key, item} -> %>
                      <.link
                        id={"admin-nav-#{key}"}
                        navigate={item[:path]}
                        aria-current={key == @active && "page"}
                        class={[
                          "nav-item nav-item-inline shrink-0 py-1.5",
                          key == @active && "active"
                        ]}
                      >
                        {item[:label]}
                      </.link>
                    <% {:group, key, group} -> %>
                      <% group_active =
                        Enum.any?(group[:items], fn {item_key, _} -> item_key == @active end) %>
                      <.menu
                        id={"admin-nav-group-#{key}"}
                        label={group[:label]}
                        position="start"
                        trigger_class={[
                          "nav-item nav-item-inline shrink-0 gap-1.5 py-1.5",
                          group_active && "active"
                        ]}
                        panel_class="w-48"
                      >
                        <:trigger>
                          <span>{group[:label]}</span>
                          <.icon name="hero-chevron-down-micro" class="size-3.5" />
                        </:trigger>
                        <li :for={{item_key, item} <- group[:items]}>
                          <.link
                            id={"admin-nav-#{item_key}"}
                            navigate={item[:path]}
                            aria-current={item_key == @active && "page"}
                            class="menu-item"
                          >
                            {item[:label]}
                          </.link>
                        </li>
                      </.menu>
                  <% end %>
                <% end %>
              </div>
            </div>

            <.configured_slot config={:admin_top_bar} current_scope={@current_scope} />
            <div class="hidden shrink-0 items-center gap-3 md:flex">
              <.command_palette_trigger id="admin-command-palette-trigger" />
              <.theme_toggle />

              <div id="admin-user-menu">
                <.menu
                  id="admin-account-menu"
                  label="Your account"
                  position="end"
                  trigger_class="gap-1.5 px-1.5 py-1 font-mono text-xs text-muted hover:text-base-content"
                  panel_class="w-56"
                >
                  <:trigger>
                    <.avatar name={@email} size="sm" />
                    <.icon name="hero-chevron-down-micro" class="size-3.5" />
                  </:trigger>
                  <li class="block truncate px-2.5 py-2 font-mono text-xs text-muted">{@email}</li>
                  <.menu_separator />
                  <li>
                    <.link id="admin-back-to-app" href={~p"/dashboard"} class="menu-item">
                      <.icon name="hero-arrow-uturn-left-mini" class="size-4 text-muted" />
                      Back to app
                    </.link>
                  </li>
                  <li :for={{key, item} <- user_menu_items(@current_scope, nil)}>
                    <.link id={"admin-user-#{dom_key(key)}"} href={item[:href]} class="menu-item">
                      <.icon name={item[:icon]} class="size-4 text-muted" /> {item[:label]}
                    </.link>
                  </li>
                  <.menu_separator />
                  <li>
                    <.link href={~p"/users/log-out"} method="delete" class="menu-item">
                      <.icon
                        name="hero-arrow-right-start-on-rectangle-mini"
                        class="size-4 text-muted"
                      /> Log out
                    </.link>
                  </li>
                </.menu>
              </div>
            </div>

            <div class="flex items-center gap-2 md:hidden">
              <.command_palette_trigger id="admin-mobile-command-palette-trigger" />
              <button
                id="admin-mobile-menu-button"
                type="button"
                aria-controls="admin-mobile-menu"
                aria-label="Toggle main menu"
                phx-click={toggle_admin_menu()}
                class="-mr-2 rounded-sm p-2 text-muted hover:bg-base-300 hover:text-base-content"
              >
                <span id="admin-mobile-menu-open-icon">
                  <.icon name="hero-bars-3" class="size-6" />
                </span>
                <span id="admin-mobile-menu-close-icon" class="hidden">
                  <.icon name="hero-x-mark" class="size-6" />
                </span>
              </button>
            </div>
          </div>
        </div>

        <div id="admin-mobile-menu" class="hidden border-t border-base-300 md:hidden">
          <div :if={@nav_entries != []} class="space-y-1 px-2 py-2">
            <%= for entry <- @nav_entries do %>
              <%= case entry do %>
                <% {:link, key, item} -> %>
                  <.link
                    id={"admin-mobile-nav-#{key}"}
                    navigate={item[:path]}
                    aria-current={key == @active && "page"}
                    class={["nav-item", key == @active && "active"]}
                  >
                    {item[:label]}
                  </.link>
                <% {:group, key, group} -> %>
                  <div id={"admin-mobile-nav-group-#{key}"} class="pt-1 first:pt-0">
                    <div class="nav-section-header">
                      {"// #{group[:label]}"}
                    </div>
                    <.link
                      :for={{item_key, item} <- group[:items]}
                      id={"admin-mobile-nav-#{item_key}"}
                      navigate={item[:path]}
                      aria-current={item_key == @active && "page"}
                      class={["nav-item", item_key == @active && "active"]}
                    >
                      {item[:label]}
                    </.link>
                  </div>
              <% end %>
            <% end %>
          </div>
          <div class="border-t border-base-300 px-2 py-3">
            <div class="flex items-center gap-3 px-3 pb-2">
              <span class="min-w-0 flex-1 truncate font-mono text-xs text-muted">{@email}</span>
              <.theme_toggle />
            </div>
            <.link href={~p"/dashboard"} class="nav-item">Back to app</.link>
            <.link
              :for={{_key, item} <- user_menu_items(@current_scope, nil)}
              href={item[:href]}
              class="nav-item"
            >{item[:label]}</.link>
            <.link href={~p"/users/log-out"} method="delete" class="nav-item">Log out</.link>
          </div>
        </div>
      </nav>

      <main id="main" tabindex="-1" class="bg-grid min-h-[calc(100vh-3.5rem)]">
        <div class="mx-auto max-w-7xl space-y-4 px-4 py-6 sm:px-6 lg:px-8">
          <.notice
            :if={@setup_pending > 0 and @active != :setup}
            id="admin-setup-banner"
            kind="warning"
          >
            <.link navigate="/admin/setup" class="ui-link">
              {ngettext(
                "1 setup step needs attention",
                "%{count} setup steps need attention",
                @setup_pending
              )}
            </.link>
          </.notice>
          <.header>
            <span id="admin-title">{@title}</span>
            <:actions :if={@actions != []}>
              <div id="admin-actions" class="flex items-center gap-2">
                {render_slot(@actions)}
              </div>
            </:actions>
          </.header>
          {render_slot(@inner_block)}
        </div>
      </main>
    </div>

    <.flash_group flash={@flash} />
    """
  end

  @doc """
  The admin section's home: the path of the first `admin_nav` item, or nil
  when there is none. Links into the admin section from elsewhere use it, so
  removing an item such as `debug_log` leaves no dead link.
  """
  @spec admin_home_path() :: String.t() | nil
  def admin_home_path do
    case first_admin_nav_item(admin_nav_entries()) do
      {_key, item} -> item[:path]
      nil -> nil
    end
  end

  defp first_admin_nav_item([]), do: nil
  defp first_admin_nav_item([{:link, key, item} | _rest]), do: {key, item}
  defp first_admin_nav_item([{:group, _key, group} | _rest]), do: hd(group[:items])

  @doc """
  Returns the parsed `:admin_nav` entries as `{:link, key, item}` or
  `{:group, key, [label: ..., items: ...]}`.

  Entries that are switched off (`key: false`), groups with no valid items, or
  malformed entries are skipped so a config mistake cannot take the admin
  section or command palette down.
  """
  @spec admin_nav_entries() :: [{:link, atom(), keyword()} | {:group, atom(), keyword()}]
  def admin_nav_entries do
    case Application.get_env(:goodbase_web, :admin_nav, []) do
      entries when is_list(entries) ->
        entries |> GoodBaseWeb.PluginAdmin.entries() |> Enum.flat_map(&parse_admin_nav_entry/1)

      _other ->
        []
    end
  end

  defp parse_admin_nav_entry({key, entry}) when is_atom(key) and is_list(entry) do
    cond do
      not Keyword.keyword?(entry) ->
        []

      is_binary(entry[:label]) and is_list(entry[:items]) ->
        items = parse_admin_nav_links(entry[:items])
        if items == [], do: [], else: [{:group, key, [label: entry[:label], items: items]}]

      is_binary(entry[:label]) and is_binary(entry[:path]) ->
        [{:link, key, entry}]

      true ->
        []
    end
  end

  defp parse_admin_nav_entry(_other), do: []

  defp parse_admin_nav_links(items) do
    for {key, item} when is_atom(key) and is_list(item) <- items,
        Keyword.keyword?(item),
        is_binary(item[:label]) and is_binary(item[:path]),
        do: {key, item}
  end

  defp toggle_admin_menu do
    %JS{}
    |> JS.toggle_class("hidden", to: "#admin-mobile-menu")
    |> JS.toggle_class("hidden", to: "#admin-mobile-menu-open-icon")
    |> JS.toggle_class("hidden", to: "#admin-mobile-menu-close-icon")
  end

  @doc """
  Shows the flash group with standard titles and content.

  ## Examples

      <.flash_group flash={@flash} />
  """
  attr :flash, :map, required: true, doc: "the map of flash messages"
  attr :id, :string, default: "flash-group", doc: "the optional id of flash container"

  slot :messages

  def flash_group(assigns) do
    ~H"""
    <div id={@id} aria-live="polite">
      <%= if assigns[:messages] not in [nil, []] do %>
        {render_slot(@messages, @flash)}
      <% else %>
        <.flash kind={:info} flash={@flash} />
        <.flash kind={:error} flash={@flash} />
      <% end %>

      <.flash
        id="client-error"
        kind={:error}
        title={gettext("We can't find the internet")}
        phx-disconnected={
          show(%JS{}, ".phx-client-error #client-error", "flex")
          |> JS.remove_attribute("hidden", to: ".phx-client-error #client-error")
        }
        phx-connected={hide("#client-error") |> JS.set_attribute({"hidden", ""})}
        hidden
      >
        {gettext("Attempting to reconnect")}
        <.spinner class="ml-1 size-3" />
      </.flash>

      <.flash
        id="server-error"
        kind={:error}
        title={gettext("Something went wrong!")}
        phx-disconnected={
          show(%JS{}, ".phx-server-error #server-error", "flex")
          |> JS.remove_attribute("hidden", to: ".phx-server-error #server-error")
        }
        phx-connected={hide("#server-error") |> JS.set_attribute({"hidden", ""})}
        hidden
      >
        {gettext("Attempting to reconnect")}
        <.spinner class="ml-1 size-3" />
      </.flash>
    </div>
    """
  end

  @doc """
  Provides the system, light and dark theme toggle.

  See <head> in root.html.heex, which applies the theme before page load and
  keeps the choice in `data-theme-preference`.
  """
  def theme_toggle(assigns) do
    ~H"""
    <div
      role="group"
      aria-label="Theme"
      class="flex items-center gap-px rounded border border-base-300 bg-base-300/50 p-px"
    >
      <button
        :for={
          {theme, label, icon} <- [
            {"system", "System theme", "hero-computer-desktop-micro"},
            {"light", "Light theme", "hero-sun-micro"},
            {"dark", "Dark theme", "hero-moon-micro"}
          ]
        }
        type="button"
        class="theme-toggle-btn flex rounded-sm p-1 text-muted transition-colors hover:bg-base-200 hover:text-base-content"
        phx-click={JS.dispatch("phx:set-theme")}
        data-phx-theme={theme}
        aria-label={label}
        title={label}
      >
        <.icon name={icon} class="size-3" />
      </button>
    </div>
    """
  end

  @doc """
  The chip shown in the top bar while the session impersonates another user
  (`current_scope.impersonator`, see `GoodBase.Accounts.Impersonation`): who
  it acts as, the time left and a button that stops it for the real session.
  On narrow screens it keeps only the icon and the stop button; its accessible
  name still says who. Renders nothing otherwise. The countdown runs in the
  browser and is display only; the server ends the impersonation at expiry.
  """
  attr :current_scope, :map, default: nil

  def impersonation_chip(
        %{current_scope: %{impersonator: %{expires_at: expires_at}, user: target}} = assigns
      ) do
    seconds = DateTime.diff(expires_at, DateTime.utc_now(), :second)

    assigns =
      assign(assigns,
        email: target.email,
        expires_at: DateTime.to_iso8601(expires_at),
        minutes_left: max(div(seconds + 59, 60), 0)
      )

    ~H"""
    <div
      id="impersonation-chip"
      role="region"
      aria-label={"Acting as #{@email}"}
      title={"Acting as #{@email}"}
      class="flex h-7 min-w-0 items-center gap-2 rounded-sm border border-warning/60 bg-warning/10 pl-2 text-xs"
    >
      <.icon name="hero-eye-mini" class="size-4 shrink-0 text-warning" />
      <span
        id="impersonation-target"
        class="hidden max-w-56 truncate font-semibold sm:inline"
      >{@email}</span>
      <span aria-hidden="true" class="hidden text-muted sm:inline">·</span>
      <span
        id="impersonation-time-left"
        phx-hook=".ImpersonationCountdown"
        phx-update="ignore"
        data-expires-at={@expires_at}
        class="hidden whitespace-nowrap font-mono sm:inline"
      >{time_left_label(@minutes_left)}</span>
      <.link
        id="stop-impersonating"
        href={~p"/impersonation"}
        method="delete"
        aria-label="Stop impersonating"
        title="Stop impersonating"
        class="flex h-full items-center rounded-r-sm border-l border-warning/60 px-1.5 hover:bg-warning/20"
      >
        <.icon name="hero-x-mark-mini" class="size-4" />
      </.link>
      <script :type={Phoenix.LiveView.ColocatedHook} name=".ImpersonationCountdown">
        // Display only: the server ends the impersonation at expiry.
        export default {
          mounted() {
            this.tick = () => {
              const left = Date.parse(this.el.dataset.expiresAt) - Date.now()
              const minutes = Math.max(Math.ceil(left / 60000), 0)
              this.el.textContent =
                minutes > 1 ? `${minutes} minutes left` : minutes === 1 ? "1 minute left" : "Ending…"
            }
            this.tick()
            this.timer = setInterval(this.tick, 15000)
          },
          destroyed() { clearInterval(this.timer) }
        }
      </script>
    </div>
    """
  end

  def impersonation_chip(assigns), do: ~H""

  defp impersonating?(scope), do: Scope.impersonating?(scope)

  defp time_left_label(0), do: "Ending…"
  defp time_left_label(1), do: "1 minute left"
  defp time_left_label(minutes), do: "#{minutes} minutes left"

  @doc """
  The brand's mark: its logo image when `GoodBaseWeb.Brand.logo/0` is set,
  otherwise its letters in a square. Decorative; the name beside it is the
  text.
  """
  def brand_mark(assigns) do
    assigns =
      assign(assigns,
        logo: GoodBaseWeb.Brand.logo(),
        dark_logo: GoodBaseWeb.Brand.logo_dark(),
        mark: GoodBaseWeb.Brand.mark()
      )

    ~H"""
    <img
      :if={@logo}
      src={@logo}
      alt=""
      class={["size-8 shrink-0 object-contain", @dark_logo && "dark:hidden"]}
    />
    <img
      :if={@dark_logo}
      src={@dark_logo}
      alt=""
      class="hidden size-8 shrink-0 object-contain dark:block"
    />
    <span :if={!@logo} class={["brand-mark", @dark_logo && "dark:hidden"]} aria-hidden="true">{@mark}</span>
    """
  end

  @doc """
  The user app's widgets in the dashboard top bar, left of the notification
  bell. Each is a function component named in
  `config :goodbase_web, :dashboard_top_bar`, a keyword list of
  `key: {Module, :function}`, rendered in that order:

      config :goodbase_web, :dashboard_top_bar,
        plan_badge: {MyAppWeb.TopBar, :plan_badge}

  A widget gets `current_scope` and `current_account` (nil outside an
  account) and renders nothing when it has nothing to show. It is a function
  component; one that keeps state renders a `live_component` itself.
  Keyword config merges by key; `key: false` removes a widget. Entries that
  do not name an exported one-argument function are skipped.
  """
  attr :current_scope, :map, required: true
  attr :current_account, :map, default: nil

  def top_bar_widgets(assigns) do
    assigns = assign(assigns, :widgets, configured_component_funs(:dashboard_top_bar))

    ~H"""
    <div
      :for={{key, fun} <- @widgets}
      id={"top-bar-widget-#{dom_key(key)}"}
      class="contents"
    >
      {fun.(%{__changed__: nil, current_scope: @current_scope, current_account: @current_account})}
    </div>
    """
  end

  @doc """
  Extra `<head>` elements configured under `config :goodbase_web, :root_head`,
  a keyword list of `key: {Module, :function}`, rendered in that order inside
  `root.html.heex`.

  Each function component receives `current_scope` and `current_account`
  (either may be nil). Keyword config merges by key; `key: false` removes an
  entry. Entries that do not name an exported one-argument function are skipped.
  """
  attr :current_scope, :map, default: nil
  attr :current_account, :map, default: nil

  attr :conn, :any, default: nil
  attr :page_title, :string, default: nil

  def root_head(assigns) do
    ~H"""
    <.configured_slot
      config={:root_head}
      conn={@conn}
      page_title={@page_title}
      current_scope={@current_scope}
      current_account={@current_account}
    />
    """
  end

  attr :config, :atom, required: true
  attr :current_scope, :map, default: nil
  attr :current_account, :map, default: nil
  attr :conn, :any, default: nil
  attr :page_title, :string, default: nil

  def configured_slot(assigns) do
    ~H"""
    <%= for {_key, fun} <- configured_component_funs(@config) do %>
      {fun.(%{
        __changed__: nil,
        current_scope: @current_scope,
        current_account: @current_account,
        conn: @conn,
        page_title: @page_title
      })}
    <% end %>
    """
  end

  @doc """
  Components rendered at the end of `<body>` in `root.html.heex`, from
  `config :goodbase_web, :root_body`, a keyword list of
  `key: {Module, :function}`.

  Each component receives `conn`, `current_scope` and `current_account` (nil
  outside an account) and renders bare with no wrapper element. Because
  `root.html.heex` runs on full HTTP requests, `@conn` is always present, so a
  component can mount a sticky LiveView with `Phoenix.LiveView.Controller.live_render/3`.
  Keyword config merges by key; `key: false` removes an entry.
  """
  attr :conn, :any, required: true
  attr :current_scope, :map, default: nil
  attr :current_account, :map, default: nil

  def root_body(assigns) do
    assigns = assign(assigns, :entries, configured_component_funs(:root_body))

    ~H"""
    <%= for {_key, fun} <- @entries do %>
      {fun.(%{
        __changed__: nil,
        conn: @conn,
        current_scope: @current_scope,
        current_account: @current_account
      })}
    <% end %>
    """
  end

  @doc """
  Renders the visible search-style trigger button for the ⌘K command palette.

  Included in the dashboard top bar and the admin nav. A user app's own layout
  can place `<Layouts.command_palette_trigger />` anywhere on a signed-in page.
  """
  attr :id, :string, default: "command-palette-trigger"
  attr :class, :any, default: nil

  def command_palette_trigger(assigns) do
    ~H"""
    <button
      :if={CommandPalette.enabled?()}
      id={@id}
      type="button"
      aria-label="Open command palette"
      phx-click={JS.dispatch("phx:open-command-palette")}
      class={[
        "inline-flex items-center gap-2 rounded-sm border border-base-300 bg-base-100 px-2.5 py-1 text-xs text-muted transition-colors hover:border-base-content/30 hover:text-base-content focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-primary",
        @class
      ]}
    >
      <.icon name="hero-magnifying-glass-mini" class="size-3.5 shrink-0" />
      <span class="hidden sm:inline">Search</span>
      <kbd
        data-palette-shortcut
        class="hidden rounded-xs border border-base-300 bg-base-200 px-1 py-0.5 font-mono text-[10px] leading-none text-muted sm:inline"
      >
        ⌘K
      </kbd>
    </button>
    """
  end

  @doc """
  Mounts the sticky `GoodBaseWeb.CommandPaletteLive` from `root.html.heex`
  when a user is signed in.
  """
  attr :conn, :any, required: true
  attr :current_scope, :map, default: nil

  def command_palette(%{conn: conn, current_scope: %Scope{user: user}} = assigns)
      when not is_nil(user) do
    palette_conn = %{conn | private: Map.delete(conn.private, :phoenix_live_view)}
    assigns = assign(assigns, :palette_conn, palette_conn)

    ~H"""
    <%= if CommandPalette.enabled?() do %>
      {live_render(@palette_conn, GoodBaseWeb.CommandPaletteLive,
        id: "command-palette",
        sticky: true,
        container: {:div, "data-phx-sticky": ""}
      )}
    <% end %>
    """
  end

  def command_palette(assigns) do
    ~H""
  end

  defp configured_component_funs(config_key) do
    host_components(config_key) ++ GoodBaseWeb.PluginEndpoint.components(config_key)
  end

  defp host_components(config_key) do
    case Application.get_env(:goodbase_web, config_key, []) do
      entries when is_list(entries) ->
        for {key, {module, function}}
            when is_atom(key) and is_atom(module) and is_atom(function) <-
              entries,
            Code.ensure_loaded?(module) and function_exported?(module, function, 1),
            do: {key, Function.capture(module, function, 1)}

      _other ->
        []
    end
  end

  # --- Sidebar ---

  @doc """
  Renders the dashboard sidebar: brand, navigation grouped under `// `
  labels, and the account switcher at its foot.

  Sections and items come from `config :goodbase_web, :dashboard_nav`, a
  keyword list of `section: [label: "...", items: [key: [...]]]`. An item
  takes:

    * `:label`, `:icon` (a hero icon name) and `:path` - required. In
      `:path`, `:account_slug` stands for the current account's slug; an
      item whose path holds it is left out when there is no account.
    * `:permission` - shown only when `GoodBase.Authorization.can?/2` allows
      it for the current scope. Left out when there is no account.
    * `:hide_while_impersonating` - left out while the session impersonates.

  Keyword config deep-merges, so a user app adds an item to a section, or a
  new section, without restating the defaults:

      config :goodbase_web, :dashboard_nav,
        account: [items: [widgets: [label: "Widgets", icon: "hero-cube",
                                    path: "/dashboard/accounts/:account_slug/widgets"]]]

  A page marks its item by assigning `active_nav: :widgets`. `key: false`
  removes an item or a whole section, including a built-in one. Malformed
  entries are skipped, and a section with no items left is not shown.
  """
  attr :active_nav, :any, default: nil
  attr :current_scope, :map, required: true
  attr :current_account, :map, default: nil

  attr :context, :map, default: nil

  def sidebar_content(assigns) do
    assigns =
      assign(assigns,
        account_base: account_dashboard_path(assigns[:current_account]),
        context: assigns[:context] || GoodBaseWeb.Dashboard.context(assigns)
      )

    ~H"""
    <div class="relative flex items-center justify-between border-b border-base-300/50 p-4">
      <.link href={@account_base} class="flex items-center gap-3">
        <.brand_mark />
        <span class="flex flex-col">
          <span class="text-sm font-semibold tracking-tight text-base-content">
            {GoodBaseWeb.Brand.name()}
          </span>
          <span class="font-mono text-[10px] uppercase tracking-wider text-muted">Dashboard</span>
        </span>
      </.link>
      <button
        type="button"
        class="-mr-2 rounded-sm p-2 text-muted hover:bg-base-300/50 lg:hidden"
        phx-click={hide_mobile_sidebar()}
        aria-label="Close menu"
      >
        <.icon name="hero-x-mark" class="size-5" />
      </button>
    </div>

    <GoodBaseWeb.Dashboard.sidebar_header context={@context} />
    <GoodBaseWeb.Dashboard.navigation context={@context} />
    <GoodBaseWeb.Dashboard.sidebar_footer context={@context} />
    <GoodBaseWeb.Dashboard.account_switcher context={@context} />
    """
  end

  @doc """
  Renders one sidebar link, highlighted when `active`.
  """
  attr :id, :string, default: nil
  attr :href, :string, required: true
  attr :icon, :string, required: true
  attr :label, :string, required: true
  attr :active, :boolean, default: false

  def sidebar_nav_item(assigns) do
    ~H"""
    <.link
      id={@id}
      href={@href}
      class={["nav-item", @active && "active"]}
      aria-current={@active && "page"}
    >
      <.icon name={@icon} class="size-5 shrink-0" />
      <span>{@label}</span>
    </.link>
    """
  end

  # --- Mobile Sidebar JS ---

  @doc "Opens the sidebar drawer below the `lg` breakpoint and focuses its first link."
  def show_mobile_sidebar do
    JS.add_class("sidebar-open", to: "#sidebar")
    |> JS.focus_first(to: "#sidebar")
  end

  @doc "Closes the sidebar drawer."
  def hide_mobile_sidebar do
    JS.remove_class("sidebar-open", to: "#sidebar")
  end

  # Sections as `{key, label, [{item_key, item}]}`, each item with its `:href`
  # resolved, in config order. `member` is `GoodBaseWeb.PluginHost.member/2`.
  def dashboard_nav_sections(scope, account, member) do
    host = Application.get_env(:goodbase_web, :dashboard_nav, [])
    host = if Keyword.keyword?(host), do: host, else: keyword_entries(host)
    nav = GoodBaseWeb.PluginNavigation.dashboard_nav(host, member)

    sections =
      for {key, section} <- keyword_entries(nav),
          is_binary(section[:label]),
          items = nav_items(section[:items], scope, account),
          items != [],
          do: {key, section[:label], items}

    sections ++ GoodBaseWeb.PluginNavigation.sections(member, account)
  end

  # The dashboard user menu's items between Admin and Log out, from
  # `config :goodbase_web, :user_menu`. Items take the same options as the
  # sidebar's (see `sidebar_content/1`); use a `-mini` icon.
  def user_menu_items(scope, account),
    do:
      nav_items(
        GoodBaseWeb.PluginAdmin.user_menu(Application.get_env(:goodbase_web, :user_menu)),
        scope,
        account
      )

  defp nav_items(items, scope, account) do
    for {key, item} <- keyword_entries(items),
        is_binary(item[:label]) and is_binary(item[:icon]) and is_binary(item[:path]),
        visible?(item, scope, account),
        href = resolve_path(item[:path], account),
        href != nil,
        do: {key, Keyword.put(item, :href, href)}
  end

  # The `key: [...]` entries of a keyword list; `key: false` and anything
  # else malformed is skipped, so a config mistake cannot take the page down.
  defp keyword_entries(list) when is_list(list) do
    for {key, value} when (is_atom(key) or is_binary(key)) and is_list(value) <- list,
        Keyword.keyword?(value),
        do: {key, value}
  end

  defp keyword_entries(_other), do: []

  defp visible?(item, scope, account) do
    permitted? =
      case item[:permission] do
        nil -> true
        permission -> account != nil and GoodBase.Authorization.can?(scope, permission)
      end

    permitted? and not (item[:hide_while_impersonating] == true and impersonating?(scope))
  end

  defp resolve_path(path, account) do
    cond do
      not String.contains?(path, ":account_slug") -> path
      account == nil -> nil
      true -> String.replace(path, ":account_slug", account.slug)
    end
  end

  # `account_users` -> "account-users", as the sidebar's element ids are.
  defp dom_key(key) when is_binary(key), do: "dynamic-" <> Base.url_encode64(key, padding: false)
  defp dom_key(key), do: key |> Atom.to_string() |> String.replace("_", "-")

  defp account_dashboard_path(nil), do: ~p"/dashboard"
  defp account_dashboard_path(account), do: ~p"/dashboard/accounts/#{account.slug}"
end
