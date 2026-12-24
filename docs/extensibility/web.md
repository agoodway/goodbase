# Web extensions

Keep product modules in your own umbrella app. Put web configuration in
`config/user_app.exs`. Keyed lists merge by name. Set a named entry to
`false` to disable it.

## Command palette

Under `:goodbase_web`, `GoodBaseWeb.CommandPalette.providers/0` still reads
`:extra_command_palette_providers` and the `:providers` list in
`:command_palette`. It takes the first usable
occurrence of each module in built-in, named, configured order. Invalid
provider entries are logged and skipped. `builtin: false` drops the built-in
and `enabled: false` returns no providers.

To migrate one module, remove it from both lists, keep its palette callbacks
and implement `GoodBase.Hooks.Provider` on it. Return this handler from
`handlers/0` and register the module as a [host provider](hooks.md)
under `:goodbase`. The web app already registers the source.

```elixir
def handlers do
  [GoodBaseWeb.CommandPalette.provider_handler(__MODULE__, "orders.search")]
end
```

The installation hook `command_palette.providers` appends providers in
hook order even at negative priorities. To preserve a named position,
use `named_provider_handler/2` and keep `{:hook, id}` in the corresponding
extra slot. Search uses `search: {:hook, "search.palette"}`. Setting that
slot to `false` removes Search from the palette. Search and command reads still run
in supervised tasks. A bridge wrapping another module declares, for example,
`legacy: [{Orders, :commands}, {Orders, :search}]` as the third argument
and delegates `call/2` to `GoodBaseWeb.CommandPalette`.

With the palette enabled, web startup and enumeration raise
`overlaps palette slot` for a repeated legacy module, a declared callback
match or a host ID matching `command_palette.providers.slot_N` (zero-based).
An invalid callback adapter raises `must use provider_handler/3`. If a
contribution fails or returns unexpected IDs, the palette logs a warning
and keeps the legacy list.

## Account plugins and rules

The [plugin host](plugins.md#account-pages) supplies fixed dashboard routes
under `/dashboard/accounts/:account_slug`. Use `/plugins` for inventory
(`plugins:view`), `/plugins/:plugin_id` for detail and `plugins:manage` for
changes. The installation inventory at `/admin/plugins` requires a superadmin.
The [rule editor](hook-rules.md) at `/plugin-rules` requires
`hooks:manage_rules` and checks each choice's configuration permissions.

Member pages at `/plugins/:plugin_id/pages/:page` check activation and
operation permissions separately. Use the current generation for actions
and the binding revision for configuration changes. Refresh stale state
before submitting again. See [API, CLI and MCP](plugins.md#api-cli-and-mcp)
for non-browser callers. Activation leaves router, plug, socket, layout
and navigation registrations in place.

## Native plugin routes

Use the [native package entry](../../app/apps/goodbase/test/fixtures/plugins/acme_native/lib/entry.ex)
and [browser fixture](../../app/apps/goodbase/test/fixtures/plugins/acme_native/lib/browser.ex)
as a pair. The host must allow each registration kind. Keep a router in one
registry. Duplicate method and path claims, operation IDs, channel namespaces
and navigation keys fail installation. Parameter names alone cannot distinguish
two paths.

* Put browser routes in `account_scope` and register `:browser_router` with its
  module and full prefix, such as `/dashboard/accounts/:account_slug/native`.
  Register a `:navigation` item with the same capability, a GET destination
  and one shared permission. For pages with distinct requirements, the router
  can implement `plugin_permission/1`. Return the required permission for
  each LiveView module and for `nil` (controller requests). This also allows
  a router without sidebar entries. The account pipeline checks the initial request.
  LiveView pins access on mount and checks it on events, parameter changes,
  messages and async results. Domain writes still need their own authorization.
* A `:post_session_plug` must share the owning router's prefix and capability.
  It runs before authentication for a matched route. Limit it to request
  preparation such as vCard negotiation.
* Register `:api_router` with the prefix and module. Declare the account
  permission and matching read or write scope on every action. OpenAPI
  enumerates installed operations independently of account activation.
  Discovery and dispatch use current account access.
* Register `:channel` with its module and namespace. Implement `permission/0`,
  `outbound_events/0` and `join/3`. Use
  `GoodBaseWeb.AppChannel.publish("app:native:" <> account_id, "changed", payload)`.
  Publishing directly to the socket topic bypasses private delivery checks.
  Revocation requires a new join even after the account re-enables the plugin.
* For `:assets`, list package-relative `js` and `css` files. Each JS file
  exports a default hook named by its basename. Use unique names. Run
  `mix do --app goodbase_web assets.build` from `app/` after installation or
  removal. Mix regenerates imports and Tailwind sources before bundling.

### Compiled client pages

Use current account discovery from `GET /api/v1/plugins` to select a page.
Keep declarative pages available when a release omits the compiled factory.
Rebuild the client to change compiled destinations.

* React accepts `pluginPages: createPluginPageRegistry([{pluginId, key, component}])`
  in the product extension. The component receives validated data and a
  generation-bound action runner. See the [test consumer](https://github.com/agoodway/goodbase-web/blob/main/src/base/test/nativePlugin.tsx).
* CLI resources can use `.plugin_member()` and `plugin_installed` with
  command names and operation IDs from the product OpenAPI document. See
  the [included and excluded builds](../../clients/cli/tests/plugins.rs).
* The [SwiftUI consumer](https://github.com/agoodway/goodbase-ios/blob/main/Fixtures/Tasks/PluginScreen.swift)
  and [GPUI consumer](https://github.com/agoodway/goodbase-desktop)
  register factories by plugin and page. Resolve again when the account,
  permissions or active generation changes.

## Routes and authentication

Register a separate router for top-level browser pages. Upstream routes win,
including the dashboard, admin and API dispatchers. Upstream verified routes
remain strict. Use a full page link when crossing routers.

```elixir
config :goodbase_web, :public_browser_router, MyAppWeb.PublicRouter
config :goodbase_web, :home_page, {:redirect, "/pricing"}
config :goodbase_web, :auth_redirects,
  signed_in: "/dashboard", signed_out: "/", no_accounts: "/welcome"

defmodule MyAppWeb.PublicRouter do
  use GoodBaseWeb.BrowserRouter

  public_scope MyAppWeb do
    live "/pricing", PricingLive, :index
    get "/auth/sso/callback", SSOController, :callback
  end

  authenticated_user_scope MyAppWeb do
    live "/welcome", OnboardingLive, :index
  end
end
```

Both scopes include the browser pipeline. The authenticated scope also
requires login on mount. Use each once per router. A primary router can be
a module or a keyed list. Optional apps add `:extra_public_browser_routers`.
For dynamic redirects use a module with `use GoodBaseWeb.AuthRedirects` and
override the callbacks you need. A saved return path takes precedence.

The compile-time `:home_page` also accepts `{:controller, Module, action}`,
`{:live, Module, action}` or `{:live, Module, action, opts}`. Its default is
the original home controller. Other compile-time options include
`:session_options` (merged with the cookie defaults), `:extra_sockets`
(a list of `{path, module, opts}`), `:extra_static_paths` (names under
`priv/static`), and `:admin_live_dashboard` (off by default, superadmins only
at `/admin/live-dashboard`).

## Account dashboard layouts

Register layout functions in `config/user_app.exs`. The application default
wraps account pages in core, optional apps and your router. The separate
`:dashboard_home` setting still chooses the account home page.

```elixir
config :goodbase_web,
  dashboard_layout: :workspace,
  dashboard_layouts: [
    workspace: {MyAppWeb.Layouts, :workspace},
    editor: {MyAppWeb.Layouts, :editor}
  ]
```

Define the functions in your app. Render the page once inside a focusable
main landmark. The shell adds flash messages and connection feedback.

```elixir
defmodule MyAppWeb.Layouts do
  use GoodBaseWeb, :html
  alias GoodBaseWeb.Dashboard

  def workspace(assigns) do
    ~H"""
    <Dashboard.shell context={@dashboard}>
      <header class="flex flex-wrap items-center gap-3">
        <Dashboard.account_switcher context={@dashboard} />
        <Dashboard.navigation context={@dashboard} orientation={:horizontal} />
        <Dashboard.header_actions context={@dashboard} />
      </header>
      <main id="main" tabindex="-1">{@inner_content}</main>
    </Dashboard.shell>
    """
  end

  def editor(assigns) do
    ~H"""
    <Dashboard.shell context={@dashboard}>
      <main id="main" tabindex="-1">{@inner_content}</main>
    </Dashboard.shell>
    """
  end
end
```

Register your dashboard router with `config :goodbase_web, :browser_router,
MyAppWeb.Router`. The separate `:public_browser_router` handles top-level
pages. Inside the dashboard router use `account_scope MyAppWeb, layout: :editor do`
for the editor's routes. Use `layout: :default` to restore Goodbase's original
dashboard. Each group has a separate LiveView session, so crossing groups
can remount the page. Use ordinary links across routers. The same membership
and mount checks run for each group.

For a custom menu, iterate over `@dashboard.navigation` as
`{section_key, label, items}`. Each `{key, item}` has a resolved `item[:href]`,
`item[:label]`, `item[:icon]` and `item[:active]`. Use full-page links for
navigation and account changes. Use `navigate` for `@dashboard.user_menu`
entries, `href` for a present `admin_path`, and `method="delete"` with
`logout_path`. The context also supplies `current_scope`, `current_account`,
`accounts`, `breadcrumbs`, `active_nav` and live `unread_count`.

Place `Dashboard.sidebar_header` and `Dashboard.sidebar_footer` wherever
their contributions belong. Header actions include palette, widgets, bell,
theme and user menu. For individual controls use `Dashboard.widgets`,
`Dashboard.notifications`, `Dashboard.user_menu`, `Layouts.theme_toggle`
and `Layouts.command_palette_trigger`.

Mount each of these controls at most once per page, counting nested controls.

- `Dashboard.header_actions` includes `Dashboard.widgets`, `Dashboard.notifications`,
  `Dashboard.user_menu` and `Dashboard.warning_target` in a custom layout.
- `Dashboard.sidebar` includes `Dashboard.account_switcher` and a navigation
  instance with the `sidebar` ID prefix.

Give each repeated `Dashboard.navigation` and `Layouts.command_palette_trigger`
a unique `id`. Missing outlets hide their
contributions. The palette shortcut and impersonation warning remain active
in an editor without any controls. `Dashboard.warning_target` reserves a
position for the warning on large screens supporting CSS anchors. Elsewhere
the warning appears above the layout. Set a registry entry to `false` to
disable it and remove any default or route references to that name.

To replace only the message UI, pass a `<:messages :let={flash}>` slot to
`Dashboard.shell`. Use `<.flash kind={:info} flash={flash} />` and its error
counterpart for built-in dismissal or send `lv:clear-flash` with the flash
key. Connection notices stay mounted.

## Sections, layout and assets

```elixir
config :goodbase_web, :account_settings_sections,
  billing: [label: "Billing", component: MyAppWeb.Billing, permission: "billing:view"]
config :goodbase_web, :user_settings_sections,
  profile: [label: "Profile", component: {MyAppWeb.Profile, :panel}]
config :goodbase_web, :registration_components, in_form: {MyAppWeb.Signup, :terms}
config :goodbase_web, :root_banner, environment: {MyAppWeb.Brand, :banner}
config :goodbase_web, :brand, logo_dark: "/images/dark.svg", favicon: "/images/icon.svg"
```

Settings and admin sections (`:admin_account_sections` and
`:admin_user_sections`) receive `current_scope` and `account` or `user`.
A LiveComponent can send its parent `{:section_flash, :info, message}` or
`:record_updated`. An account permission controls visibility. Recheck
permissions in the context for every write. The admin user page lists all
memberships and requires recent login to grant or revoke superadmin access.

Registration slots `:above_form`, `:in_form` and `:below_form` receive
`form` and `current_scope`. Rendering an input does not persist a new field.
Enabled sign-in methods appear unless `show_on_registration?/0` returns false.

Use keyed function components for `:root_head`, `:root_banner`,
`:public_nav`, `:public_footer`, `:sidebar_header`, `:sidebar_footer`
and `:admin_top_bar`. Root slots include `conn` and `page_title`. The admin
menu uses `:user_menu` and hides links requiring an account. Dashboard
`:show_notification_bell` and `:show_account_switcher` default to true.
The brand setting `:title_suffix` includes its separator.

Your existing `assets/js/user_app.js` can export `hooks`, `uploaders`,
`params`, `dom` and `metadata`. The LiveSocket retains the upstream CSRF token.
The optional support widget uses a runtime colocated hook. If deploying a
strict script policy, allow that hook with the same nonce policy as inline
scripts.

## API, webhooks and request processing

Register `:api_router` or keyed `:extra_api_routers` using
`GoodBaseWeb.ApiRouter`. Use full paths and pipe through
`:api_authenticated`. Additional API versions such as
`config :goodbase_web, :extra_api_prefixes, ["/api/v2"]` require recompilation.
Each controller must use `GoodBaseWeb.ApiAccess` and declare every action.
Only `access :health, public: true` opts an action out of bearer authentication.
It cannot be combined with any other access option. Its OpenAPI operation
has empty security requirements. Service accounts may call an action with a
permission unless it has `service_account: false`. An action with
`permission: nil` refuses them unless it has `service_account: true`. Add
`:cors_headers` and
`:cors_expose_headers` as lists of header names. Configure
`GoodBaseWeb.ApiSpec` with `version`, `description`, `servers`, `tags` and
`security_schemes` using OpenApiSpex values.

```elixir
config :goodbase_web, :extra_webhook_receivers,
  provider: {"provider", MyAppWeb.Handshake, []}
config :goodbase_web, :cache_body_paths, ["/events", {:prefix, "/hooks"}, {"PUT", "/signed"}]
config :goodbase_web, :post_session_plugs, trace: {MyAppWeb.Trace, []}
config :goodbase_web, :user_on_mount, locale: MyAppWeb.Locale
config :goodbase_web, :api_channels, widgets: MyAppWeb.WidgetChannel
```

Webhook receivers handle GET and POST under `/webhooks/in`. A module alone
or `{:all, module, opts}` matches every suffix. Receivers run in order until
one responds or halts. The legacy receiver handles remaining POST requests.
Verify requests before writes and reject oversized raw bodies. Additional
body matchers retain parsed request bytes in `conn.assigns.raw_body`.

Named plugs also run in `:pre_parser_plugs`, `:browser_plugs`, `:api_plugs`
and `:api_authenticated_plugs`. Named mount hooks accept modules or
`{module, arg}` under `:public_on_mount`, `:user_on_mount`, `:account_on_mount`
and `:admin_on_mount`. Configure error views in the endpoint's
`render_errors` formats. A `:fallback_error_handler` module or
`{module, function}` receives the connection and error tuple. Return a
connection or `:unhandled` for the built-in fallback.

Register channel names with a keyword list or string-keyed map. Downstream
channels can intercept outgoing events. Add periodic telemetry with
`GoodBaseWeb.Telemetry.register_periodic_measurements([{MyApp.Metrics, :emit, []}])`
at application start.

## Sibling test suites

Import `GoodBaseWeb.TestHelpers` in the sibling connection case. Use
`setup :register_and_log_in_user` or `setup :register_and_log_in_superadmin`
with a sandbox owner and a `:conn` context. Both return `:user`, `:scope`
and a session-ready `:conn` usable with `Phoenix.LiveViewTest.live/2`.
Use `log_in_user(conn, user)` for existing fixtures.

```elixir
import GoodBaseWeb.DesignGuards
test "shared design rules", do: assert_templates!(Path.expand("../lib", __DIR__))
```

Use `assert_css!/1` on a stylesheet. Both helper modules are compiled with
`goodbase_web` in the test environment.

## Installation-wide web contributions

Use a separate `:public_router` or `:admin_router` with
`%{module: MyApp.Router, prefixes: ["/example"]}`. Each route must use
the corresponding host pipeline. Administrative paths start with
`/admin/`. Register an `:admin_navigation` entry with `path`, `label`,
`item` and optional `group`. A `:user_menu` entry supplies `path`,
`label` and `hide_while_impersonating`. Menus require a reachable GET.

Use `:pre_parser_plug` with a module and prefix or prefixes for raw
requests. A host can relocate the mount through `:plugin_mounts`.
Use `%{module: MyApp.Plug}` for `:browser_plug` and the corresponding
LiveView hook module for `:account_on_mount`. For `:root_head` and
`:root_body`, give the module and the atom name of a one-argument component
in `function`. A `:command_palette_provider` references a named hook
through `%{hook: "example.palette"}` from the same package.

Declare a `:socket` with `module`, `path` and `profile` (`:guest` or
`:member`). Mirror it in the host's compile-time `:goodbase_web`
`:plugin_sockets` list as `{plugin_id, key, path, module, profile}`.
For resource channels send through private PubSub so each delivery can
recheck resource membership. Never publish directly to the public topic.
For packaged WebRTC set `:extra_live_dashboard_pages` to include
`webrtc: ExWebRTCDashboard` only when admitted. The page stays with the
dashboard dependency. Remove socket and dashboard inputs together with
admission, then clean the affected Web build and recompile both mounts.
