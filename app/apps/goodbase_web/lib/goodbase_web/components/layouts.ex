defmodule GoodBaseWeb.Layouts do
  @moduledoc """
  Layouts and related functionality used by the application.
  """
  use GoodBaseWeb, :html

  # Embed all files in layouts/* within this module.
  # The default root.html.heex file contains the HTML
  # skeleton of your application, namely HTML headers
  # and other static content.
  embed_templates "layouts/*"

  @doc """
  Renders your app layout.

  This function is typically invoked from every template,
  and it often contains your application menu, sidebar,
  or similar.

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
    <header class="navbar px-4 sm:px-6 lg:px-8">
      <div class="flex-1">
        <a href="/" class="flex-1 flex w-fit items-center gap-2">
          <img src={~p"/images/logo.svg"} width="36" />
          <span class="text-sm font-semibold">v{Application.spec(:phoenix, :vsn)}</span>
        </a>
      </div>
      <div class="flex-none">
        <ul class="flex px-1 space-x-4 items-center">
          <li>
            <a href="https://phoenixframework.org/" class="btn btn-ghost">Website</a>
          </li>
          <li>
            <a href="https://github.com/phoenixframework/phoenix" class="btn btn-ghost">GitHub</a>
          </li>
          <li>
            <.theme_toggle />
          </li>
          <li>
            <a href="https://phoenix.hexdocs.pm/overview.html" class="btn btn-primary">
              Get Started <span aria-hidden="true">&rarr;</span>
            </a>
          </li>
        </ul>
      </div>
    </header>

    <main class="px-4 py-20 sm:px-6 lg:px-8">
      <div class={["mx-auto space-y-4", if(@wide, do: "max-w-6xl", else: "max-w-2xl")]}>
        {render_slot(@inner_block)}
      </div>
    </main>

    <.flash_group flash={@flash} />
    """
  end

  @doc """
  Renders the admin layout: a dark top nav, a title band and the content.

  Nav items come from `config :goodbase_web, :admin_nav`, a keyword list of
  `key: [label: "...", path: "..."]`. A user app adds an item under its own
  key and passes that key as `active` on its pages. `key: false` removes an
  item, including a built-in one.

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
    items = admin_nav_items()

    home =
      case items do
        [{_key, first} | _rest] -> first[:path]
        [] -> ~p"/dashboard"
      end

    assigns =
      assign(assigns,
        items: items,
        home: home,
        email: assigns.current_scope.user.email,
        initial: assigns.current_scope.user.email |> String.first() |> String.upcase()
      )

    ~H"""
    <div class="min-h-screen bg-base-200/40">
      <nav id="admin-nav" class="sidebar-panel">
        <div class="mx-auto max-w-7xl px-4 sm:px-6 lg:px-8">
          <div class="flex h-16 items-center justify-between">
            <div class="flex items-center">
              <.link href={@home} class="flex shrink-0 items-baseline gap-2">
                <span class="text-sm font-bold tracking-tight text-white/90">GoodBase</span>
                <span class="text-[0.65rem] font-semibold uppercase tracking-widest text-white/40">
                  Admin
                </span>
              </.link>
              <div class="hidden md:block">
                <div class="ml-10 flex items-baseline space-x-4">
                  <.link
                    :for={{key, item} <- @items}
                    id={"admin-nav-#{key}"}
                    navigate={item[:path]}
                    aria-current={key == @active && "page"}
                    class={["text-sm", admin_nav_class(key == @active)]}
                  >
                    {item[:label]}
                  </.link>
                </div>
              </div>
            </div>

            <div class="hidden md:block">
              <div class="ml-4 flex items-center gap-x-4 md:ml-6">
                <.link
                  id="admin-back-to-app"
                  href={~p"/dashboard"}
                  class="flex items-center gap-1.5 text-sm font-medium text-white/60 transition-colors hover:text-white"
                >
                  <.icon name="hero-arrow-uturn-left-mini" class="size-4" /> Back to app
                </.link>

                <.theme_toggle />

                <div id="admin-user-menu" class="dropdown dropdown-end">
                  <div
                    tabindex="0"
                    role="button"
                    class="flex size-8 items-center justify-center rounded-full bg-white/10 text-xs font-bold text-white/80 outline -outline-offset-1 outline-white/10 transition-colors hover:bg-white/20 focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-primary"
                  >
                    <span class="sr-only">Open user menu</span>
                    <span aria-hidden="true">{@initial}</span>
                  </div>
                  <ul
                    tabindex="0"
                    class="dropdown-content menu z-10 mt-2 w-56 rounded-lg bg-base-100 p-1 text-base-content shadow-xl ring-1 ring-base-300/50"
                  >
                    <li class="menu-title max-w-full">
                      <span class="block truncate text-xs font-medium">{@email}</span>
                    </li>
                    <li>
                      <.link href={~p"/users/settings"} class="text-sm">
                        <.icon name="hero-cog-6-tooth-mini" class="size-4" /> Settings
                      </.link>
                    </li>
                    <li>
                      <.link href={~p"/users/log-out"} method="delete" class="text-sm">
                        <.icon name="hero-arrow-right-start-on-rectangle-mini" class="size-4" />
                        Sign out
                      </.link>
                    </li>
                  </ul>
                </div>
              </div>
            </div>

            <div class="-mr-2 flex md:hidden">
              <button
                id="admin-mobile-menu-button"
                type="button"
                aria-controls="admin-mobile-menu"
                phx-click={toggle_admin_menu()}
                class="inline-flex items-center justify-center rounded-md p-2 text-white/60 hover:bg-white/5 hover:text-white focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-primary"
              >
                <span class="sr-only">Toggle main menu</span>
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

        <div id="admin-mobile-menu" class="hidden md:hidden">
          <div :if={@items != []} class="space-y-1 px-2 pt-2 pb-3 sm:px-3">
            <.link
              :for={{key, item} <- @items}
              id={"admin-mobile-nav-#{key}"}
              navigate={item[:path]}
              aria-current={key == @active && "page"}
              class={["block text-base", admin_nav_class(key == @active)]}
            >
              {item[:label]}
            </.link>
          </div>
          <div class="border-t border-white/10 pt-4 pb-3">
            <div class="flex items-center gap-3 px-5">
              <div class="flex size-10 shrink-0 items-center justify-center rounded-full bg-white/10 text-sm font-bold text-white/80">
                {@initial}
              </div>
              <div class="min-w-0 flex-1 truncate text-sm font-medium text-white/70">{@email}</div>
              <.theme_toggle />
            </div>
            <div class="mt-3 space-y-1 px-2">
              <.link href={~p"/dashboard"} class={["block text-base", admin_nav_class(false)]}>
                Back to app
              </.link>
              <.link href={~p"/users/settings"} class={["block text-base", admin_nav_class(false)]}>
                Settings
              </.link>
              <.link
                href={~p"/users/log-out"}
                method="delete"
                class={["block text-base", admin_nav_class(false)]}
              >
                Sign out
              </.link>
            </div>
          </div>
        </div>
      </nav>

      <header class="border-b border-base-300/60 bg-base-100">
        <div class="mx-auto flex max-w-7xl flex-wrap items-center justify-between gap-4 px-4 py-6 sm:px-6 lg:px-8">
          <h1 id="admin-title" class="text-3xl font-bold tracking-tight text-base-content">
            {@title}
          </h1>
          <div :if={@actions != []} id="admin-actions" class="flex items-center gap-2">
            {render_slot(@actions)}
          </div>
        </div>
      </header>

      <main>
        <div class="mx-auto max-w-7xl space-y-4 px-4 py-6 sm:px-6 lg:px-8">
          {render_slot(@inner_block)}
        </div>
      </main>
    </div>

    <.flash_group flash={@flash} />
    """
  end

  # Entries that are switched off (`key: false`) or malformed are skipped, so a
  # config mistake cannot take the admin section down.
  defp admin_nav_items do
    case Application.get_env(:goodbase_web, :admin_nav, []) do
      items when is_list(items) ->
        for {key, item} when is_atom(key) and is_list(item) <- items,
            Keyword.keyword?(item),
            is_binary(item[:label]) and is_binary(item[:path]),
            do: {key, item}

      _other ->
        []
    end
  end

  defp admin_nav_class(true = _active?),
    do: "rounded-md px-3 py-2 font-medium bg-black/30 text-white"

  defp admin_nav_class(false),
    do:
      "rounded-md px-3 py-2 font-medium text-white/70 transition-colors hover:bg-white/5 hover:text-white"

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

  def flash_group(assigns) do
    ~H"""
    <div id={@id} aria-live="polite">
      <.flash kind={:info} flash={@flash} />
      <.flash kind={:error} flash={@flash} />

      <.flash
        id="client-error"
        kind={:error}
        title={gettext("We can't find the internet")}
        phx-disconnected={
          show(".phx-client-error #client-error")
          |> JS.remove_attribute("hidden", to: ".phx-client-error #client-error")
        }
        phx-connected={hide("#client-error") |> JS.set_attribute({"hidden", ""})}
        hidden
      >
        {gettext("Attempting to reconnect")}
        <.icon name="hero-arrow-path" class="ml-1 size-3 motion-safe:animate-spin" />
      </.flash>

      <.flash
        id="server-error"
        kind={:error}
        title={gettext("Something went wrong!")}
        phx-disconnected={
          show(".phx-server-error #server-error")
          |> JS.remove_attribute("hidden", to: ".phx-server-error #server-error")
        }
        phx-connected={hide("#server-error") |> JS.set_attribute({"hidden", ""})}
        hidden
      >
        {gettext("Attempting to reconnect")}
        <.icon name="hero-arrow-path" class="ml-1 size-3 motion-safe:animate-spin" />
      </.flash>
    </div>
    """
  end

  @doc """
  Provides dark vs light theme toggle based on themes defined in app.css.

  See <head> in root.html.heex which applies the theme before page load.
  """
  def theme_toggle(assigns) do
    ~H"""
    <div class="theme-toggle card relative flex flex-row items-center border-2 border-base-300 bg-base-300 rounded-full">
      <div class="theme-toggle-thumb absolute w-1/3 h-full rounded-full border-1 border-base-200 bg-base-100 brightness-200 left-0 [[data-theme=light]_&]:left-1/3 [[data-theme=dark]_&]:left-2/3 [[data-theme-source=system]_&]:!left-0 transition-[left]" />

      <button
        class="flex p-2 cursor-pointer w-1/3"
        phx-click={JS.dispatch("phx:set-theme")}
        data-phx-theme="system"
      >
        <.icon name="hero-computer-desktop-micro" class="size-4 opacity-75 hover:opacity-100" />
      </button>

      <button
        class="flex p-2 cursor-pointer w-1/3"
        phx-click={JS.dispatch("phx:set-theme")}
        data-phx-theme="light"
      >
        <.icon name="hero-sun-micro" class="size-4 opacity-75 hover:opacity-100" />
      </button>

      <button
        class="flex p-2 cursor-pointer w-1/3"
        phx-click={JS.dispatch("phx:set-theme")}
        data-phx-theme="dark"
      >
        <.icon name="hero-moon-micro" class="size-4 opacity-75 hover:opacity-100" />
      </button>
    </div>
    """
  end

  # --- Sidebar ---

  @doc """
  Renders the dashboard sidebar: logo, navigation and the signed-in user.
  """
  attr :active_nav, :atom, required: true
  attr :current_scope, :map, required: true
  attr :current_account, :map, default: nil
  attr :id_prefix, :string, default: "sidebar", doc: "Keeps item ids unique when rendered twice."

  def sidebar_content(assigns) do
    assigns = assign(assigns, :account_base, account_dashboard_path(assigns[:current_account]))

    ~H"""
    <%!-- Logo --%>
    <div class="flex h-14 shrink-0 items-center px-5 border-b border-white/[0.06]">
      <.link href={~p"/dashboard"} class="flex items-center gap-2.5">
        <span class="text-sm font-bold tracking-tight text-white/90">GoodBase</span>
      </.link>
    </div>

    <%!-- Navigation --%>
    <nav class="flex flex-1 flex-col px-3 py-4">
      <ul role="list" class="flex flex-1 flex-col gap-y-5">
        <li>
          <p class="px-2 mb-2 text-[0.65rem] font-semibold uppercase tracking-widest text-white/30">
            Overview
          </p>
          <ul role="list" class="space-y-0.5">
            <.sidebar_nav_item
              href={@account_base}
              icon="hero-squares-2x2"
              label="Dashboard"
              active={@active_nav == :dashboard}
            />
          </ul>
        </li>

        <li :if={@current_account}>
          <p class="px-2 mb-2 text-[0.65rem] font-semibold uppercase tracking-widest text-white/30">
            Account
          </p>
          <ul role="list" class="space-y-0.5">
            <.sidebar_nav_item
              :if={GoodBase.Authorization.can?(@current_scope, "members:view")}
              id={"#{@id_prefix}-account-users"}
              href={"#{@account_base}/users"}
              icon="hero-users"
              label="Users"
              active={@active_nav == :account_users}
            />
            <.sidebar_nav_item
              :if={GoodBase.Authorization.can?(@current_scope, "roles:view")}
              id={"#{@id_prefix}-account-roles"}
              href={"#{@account_base}/roles"}
              icon="hero-shield-check"
              label="Roles"
              active={@active_nav == :account_roles}
            />
            <.sidebar_nav_item
              :if={GoodBase.Authorization.can?(@current_scope, "api_keys:manage")}
              id={"#{@id_prefix}-api-keys"}
              href={"#{@account_base}/api-keys"}
              icon="hero-key"
              label="API keys"
              active={@active_nav == :api_keys}
            />
          </ul>
        </li>

        <%!-- Add more nav groups here --%>
        <%!--
        <li>
          <p class="px-2 mb-2 text-[0.65rem] font-semibold uppercase tracking-widest text-white/30">
            Management
          </p>
          <ul role="list" class="space-y-0.5">
            <.sidebar_nav_item
              href={"#{@account_base}/resources"}
              icon="hero-folder"
              label="Resources"
              active={@active_nav == :resources}
            />
          </ul>
        </li>
        --%>

        <%!-- Bottom section --%>
        <li class="mt-auto">
          <ul role="list" class="space-y-0.5">
            <.sidebar_nav_item
              href={~p"/users/settings"}
              icon="hero-cog-6-tooth"
              label="Settings"
              active={@active_nav == :settings}
            />
          </ul>

          <%!-- User info --%>
          <div class="mt-3 pt-3 border-t border-white/[0.06]">
            <div class="flex items-center gap-2.5 px-2 py-1.5">
              <div class="flex h-7 w-7 shrink-0 items-center justify-center rounded-full bg-white/10 text-xs font-bold text-white/70">
                {@current_scope.user.email |> String.first() |> String.upcase()}
              </div>
              <div class="min-w-0 flex-1">
                <p class="truncate text-xs font-medium text-white/70">
                  {@current_scope.user.email}
                </p>
              </div>
            </div>
          </div>
        </li>
      </ul>
    </nav>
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
    <li>
      <.link
        id={@id}
        href={@href}
        class={[
          "group flex items-center gap-x-2.5 rounded-md px-2 py-1.5 text-[0.8125rem] font-medium transition-colors",
          if(@active,
            do: "bg-white/10 text-white",
            else: "text-white/60 hover:bg-white/[0.06] hover:text-white/80"
          )
        ]}
      >
        <.icon
          name={@icon}
          class={[
            "size-[1.125rem] shrink-0",
            if(@active,
              do: "text-primary",
              else: "text-white/30 group-hover:text-white/60"
            )
          ]}
        />
        {@label}
      </.link>
    </li>
    """
  end

  # --- Mobile Sidebar JS ---

  @doc """
  Slides the mobile sidebar in.
  """
  def show_mobile_sidebar do
    %JS{}
    |> JS.show(
      to: "#mobile-sidebar-backdrop",
      transition: {"transition-opacity ease-linear duration-300", "opacity-0", "opacity-100"}
    )
    |> JS.show(
      to: "#mobile-sidebar-overlay",
      transition: {"transition-opacity ease-linear duration-300", "opacity-0", "opacity-100"}
    )
    |> JS.show(
      to: "#mobile-sidebar-panel",
      transition:
        {"transition ease-in-out duration-300 transform", "-translate-x-full", "translate-x-0"}
    )
    |> JS.focus_first(to: "#mobile-sidebar-panel")
  end

  @doc """
  Slides the mobile sidebar out.
  """
  def hide_mobile_sidebar do
    %JS{}
    |> JS.hide(
      to: "#mobile-sidebar-panel",
      transition:
        {"transition ease-in-out duration-300 transform", "translate-x-0", "-translate-x-full"}
    )
    |> JS.hide(
      to: "#mobile-sidebar-overlay",
      transition: {"transition-opacity ease-linear duration-300", "opacity-100", "opacity-0"}
    )
    |> JS.hide(
      to: "#mobile-sidebar-backdrop",
      transition: {"transition-opacity ease-linear duration-300", "opacity-100", "opacity-0"},
      time: 300
    )
  end

  defp account_dashboard_path(nil), do: ~p"/dashboard"
  defp account_dashboard_path(account), do: ~p"/dashboard/accounts/#{account.slug}"
end
