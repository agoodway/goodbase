# Admin Layout Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Give the `/admin` section its own stacked layout (dark top nav, title band, content) and move the debug log pages onto it.

**Architecture:** One new function component, `GoodBaseWeb.Layouts.admin/1`, beside the existing `app/1`. Nav items are read at render time from `config :goodbase_web, :admin_nav`, so a user app adds items through config. Menus use daisyUI and `Phoenix.LiveView.JS`; no new dependency.

**Tech Stack:** Phoenix 1.8 function components, HEEx, Tailwind v4, daisyUI theme tokens, `Phoenix.LiveViewTest`.

**Spec:** `docs/superpowers/specs/2026-12-07-admin-layout-design.md`. The visual reference is the Tailwind Plus stacked shell pasted in the conversation; follow its structure and spacing (`h-16` nav, `max-w-7xl px-4 sm:px-6 lg:px-8` columns, `md` breakpoint for the mobile menu, `text-3xl font-bold tracking-tight` title).

## Global Constraints

- All paths are under `app/`. Run commands from `app/`.
- No `@tailwindplus/elements`, no npm, no external script tag, no inline `<script>`.
- No hardcoded gray/indigo palette. Use daisyUI tokens (`bg-base-100`, `text-base-content`, `border-base-300`, `text-primary`) and the existing `.sidebar-panel` class for the dark nav bar.
- `apps/goodbase_web` is an upstream app: nothing product-specific goes in it.
- Use `<.icon name="hero-...">` for icons and `<.link>` for links. Sign out is `<.link href={~p"/users/log-out"} method="delete">`.
- Do not change `Layouts.app/1` or `layouts/dashboard.html.heex`.
- Do not commit. Most of the tree is untracked and the owner commits.
- Finish with `mix precommit` passing.

## Review Focus

- A user whose email is long: the nav must truncate it, not wrap or push the menu button off screen. Pinned by the `truncate` assertion in Task 1.
- `:admin_nav` unset or empty: the layout renders with no nav links and does not raise. Pinned in Task 1.
- `active` naming a key that is not in the config: no item is marked current and nothing raises. Pinned in Task 1.
- A non-superadmin requesting an admin page: still a 404, with no layout markup. Covered by the existing `user_auth_superadmin_test.exs`; rerun it in Task 2.
- Flash messages on admin pages: still rendered. Pinned by the `#flash-group` assertion in Task 1.

---

### Task 1: `Layouts.admin/1` and its nav config

**Files:**
- Modify: `apps/goodbase_web/lib/goodbase_web/components/layouts.ex` (add `admin/1` after `app/1`; add private JS helpers near `show_mobile_sidebar/0`)
- Modify: `config/config.exs` (after the `config :goodbase_web, namespace: ...` block)
- Create: `apps/goodbase_web/test/goodbase_web/components/layouts_admin_test.exs`

**Interfaces:**
- Produces: `GoodBaseWeb.Layouts.admin/1` with attrs `flash :map` (required), `current_scope :map` (required), `title :string` (required), `active :atom` (default `nil`); slots `inner_block` (required), `actions`.
- Produces: config `config :goodbase_web, :admin_nav, debug_log: [label: "Debug log", path: "/admin/debug-log"]`.
- Produces DOM ids: `admin-nav`, `admin-nav-<key>` (desktop link), `admin-mobile-nav-<key>` (mobile link), `admin-mobile-menu`, `admin-mobile-menu-button`, `admin-back-to-app`, `admin-user-menu`, `admin-title`, `admin-actions`.

- [ ] **Step 1: Write the failing tests**

`use GoodBaseWeb.ConnCase, async: false` (the tests change application env). Build `current_scope` from `GoodBase.AccountsFixtures.superadmin_fixture/1` and `GoodBase.Accounts.Scope.for_user/1`. Render with `import Phoenix.Component` and `rendered_to_string(~H"...")`, then assert with `LazyHTML`. Restore `:admin_nav` in `on_exit`.

```elixir
test "renders the title, the content and the flash group" do
  # <Layouts.admin flash={%{}} current_scope={scope} title="Debug log">body-text</Layouts.admin>
  # #admin-title text == "Debug log"; html contains "body-text"; #flash-group exists
end

test "renders the actions slot beside the title" do
  # <:actions><a id="an-action">x</a></:actions> → #admin-actions #an-action exists
end

test "renders one desktop and one mobile link per configured item" do
  # default config → #admin-nav-debug_log and #admin-mobile-nav-debug_log, both href="/admin/debug-log"
end

test "marks only the active item as the current page" do
  # put_env admin_nav: debug_log + billing: [label: "Billing", path: "/admin/billing"]
  # active={:billing} → #admin-nav-billing[aria-current=page] exists;
  # #admin-nav-debug_log[aria-current] does not
end

test "an unknown active key marks nothing" do
  # active={:nope} → no [aria-current] inside #admin-nav
end

test "renders with no links when admin_nav is empty or unset" do
  # put_env [] then delete_env → renders, no a[id^=admin-nav-]
end

test "shows the user's email initial and truncates the email" do
  # user email "a-very-long-address-for-testing@example.com"
  # #admin-user-menu contains "A"; the element holding the full email has class "truncate"
end

test "links back to the app, to settings and to sign out" do
  # #admin-back-to-app[href="/dashboard"]; a[href="/users/settings"]; a[href="/users/log-out"][data-method=delete]
end

test "the mobile menu starts hidden and has a toggle button" do
  # #admin-mobile-menu has class "hidden"; #admin-mobile-menu-button[phx-click] exists
end
```

- [ ] **Step 2: Run the tests to verify they fail**

Run: `mix test apps/goodbase_web/test/goodbase_web/components/layouts_admin_test.exs`
Expected: FAIL, `GoodBaseWeb.Layouts.admin/1 is undefined`.

- [ ] **Step 3: Add the default nav config**

In `config/config.exs`:

```elixir
# Admin nav items. A user app adds its own under a new key; keyword config
# merges by key, so the defaults stay.
config :goodbase_web, :admin_nav, debug_log: [label: "Debug log", path: "/admin/debug-log"]
```

- [ ] **Step 4: Implement `admin/1`**

Structure, top to bottom:

1. `<nav id="admin-nav" class="sidebar-panel">`: `h-16` row in the `max-w-7xl` column. Left: "GoodBase" wordmark linking to the first configured item's path, or to `/dashboard` when there is none; then the desktop links (`hidden md:flex`). Right (`hidden md:flex`): `#admin-back-to-app`, `<.theme_toggle />`, and `#admin-user-menu`, a daisyUI `dropdown dropdown-end` with the initial avatar, Settings and Sign out. Far right below `md`: `#admin-mobile-menu-button`.
2. `#admin-mobile-menu` (`hidden md:hidden` initially): mobile links, then the initial, the email (`truncate`), Back to app, Settings, Sign out.
3. Title band: `bg-base-100 border-b border-base-300`, holding `<h1 id="admin-title">` and `<div id="admin-actions" :if={@actions != []}>`.
4. `<main>` in the `max-w-7xl` column: `{render_slot(@inner_block)}`.
5. `<.flash_group flash={@flash} />`.

Link classes: current `bg-black/30 text-white`, default `text-white/70 hover:bg-white/5 hover:text-white`, plus `rounded-md px-3 py-2 text-sm font-medium` (`text-base` and `block` in the mobile menu). The current link carries `aria-current="page"`; others omit the attribute.

The toggle is a private `toggle_admin_menu/0` returning `JS.toggle_class("hidden", to: "#admin-mobile-menu")`, also swapping the button's bars and x-mark icons. Read items with `Application.get_env(:goodbase_web, :admin_nav, [])`.

- [ ] **Step 5: Run the tests to verify they pass**

Run: `mix test apps/goodbase_web/test/goodbase_web/components/layouts_admin_test.exs`
Expected: 9 tests, 0 failures.

### Task 2: Move the debug log pages onto the layout

**Files:**
- Modify: `apps/goodbase_web/lib/goodbase_web/live/admin/debug_log_live/index.ex` (the `render/1` at about line 180)
- Modify: `apps/goodbase_web/lib/goodbase_web/live/admin/debug_log_live/show.ex` (the `render/1` at about line 35)
- Modify: `apps/goodbase_web/test/goodbase_web/live/admin/debug_log_live_test.exs`
- Modify: `AGENTS.md` in `app/` (a short "Admin section" note)

**Interfaces:**
- Consumes: `Layouts.admin/1` and the DOM ids from Task 1.

- [ ] **Step 1: Write the failing tests**

Add to `debug_log_live_test.exs`, in the superadmin-logged-in setup that file already uses:

```elixir
test "the list page uses the admin layout with Debug log current", %{conn: conn} do
  {:ok, view, _html} = live(conn, ~p"/admin/debug-log")
  assert has_element?(view, "#admin-title", "Debug log")
  assert has_element?(view, "#admin-nav-debug_log[aria-current=page]")
end

test "the entry page uses the admin layout and keeps its back link", %{conn: conn} do
  # insert an entry the way the file's other show tests do
  {:ok, view, _html} = live(conn, ~p"/admin/debug-log/#{entry.id}")
  assert has_element?(view, "#admin-nav-debug_log[aria-current=page]")
  assert has_element?(view, "#admin-actions #debug-log-back")
end
```

- [ ] **Step 2: Run them to verify they fail**

Run: `mix test apps/goodbase_web/test/goodbase_web/live/admin/debug_log_live_test.exs`
Expected: the two new tests FAIL on `#admin-title` / `#admin-nav-debug_log`.

- [ ] **Step 3: Switch both pages**

- Index: `<Layouts.admin flash={@flash} current_scope={@current_scope} title="Debug log" active={:debug_log}>`. Drop the `<.header>` title; keep its subtitle sentence as a plain paragraph at the top of the content.
- Show: `title="Debug log entry"`, `active={:debug_log}`. Move the `#debug-log-back` link into `<:actions>`. Keep the event name as the first line of the content, in the same mono style.

- [ ] **Step 4: Document the extension point**

Add to `app/AGENTS.md` after "Telemetry and the debug log": admin LiveViews render inside `<Layouts.admin flash={@flash} current_scope={@current_scope} title="..." active={:key}>` and go in the existing `live_session :admin`; a user app adds a nav item with `config :goodbase_web, :admin_nav, key: [label: "...", path: "..."]`.

- [ ] **Step 5: Run the affected tests**

Run: `mix test apps/goodbase_web/test/goodbase_web/live/admin apps/goodbase_web/test/goodbase_web/user_auth_superadmin_test.exs apps/goodbase_web/test/goodbase_web/components`
Expected: 0 failures.

- [ ] **Step 6: Look at it in the browser**

Start the server (`just up` from the repo root), sign in as `user@example.com` / `password1234password1234`, open `/admin/debug-log` and one entry. Check the light and dark themes, and a narrow window: the menu button opens and closes the mobile menu.

- [ ] **Step 7: Run the full gate**

Run: `mix precommit`
Expected: passes.
