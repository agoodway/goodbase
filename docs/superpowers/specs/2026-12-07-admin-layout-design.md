# Admin layout design

## Intent

The `/admin` section is for the people who operate an installation. Its two pages (debug log list and detail) render inside `Layouts.app`, which is still the Phoenix starter header. Give the section its own layout, modelled on the Tailwind Plus "stacked" application shell: a dark top nav with links, a profile menu, a mobile menu, a page-title band, then the content.

## Goals

- A `Layouts.admin` function component in `apps/goodbase_web/lib/goodbase_web/components/layouts.ex`.
- Both debug log pages use it.
- A user app can add admin nav items without editing an upstream file.

## Non-goals

- New admin pages.
- A notifications bell or photo avatars.
- Changes to `Layouts.app` or the dashboard layout.

## Anti-goals

- Adding `@tailwindplus/elements`, npm, or an external script tag.
- Hardcoded gray/indigo colours that ignore the light and dark themes.

## Constraints

- `apps/goodbase_web` is an upstream app: keep it generic, and give user apps an extension point.
- The web app has no npm setup, and `app/AGENTS.md` allows only the `app.js` and `app.css` bundles.
- Colours come from the daisyUI theme tokens in `assets/css/app.css`.

## Approaches

1. **Port the template's structure, rebuild its behaviour with what the app has (picked).** The profile menu is a daisyUI dropdown and the mobile menu toggles with `Phoenix.LiveView.JS`, as the dashboard layout already does. Colours use theme tokens, with the nav on the existing always-dark `.sidebar-panel` colour. No new dependency.
2. **Install `@tailwindplus/elements` and use the template as pasted.** Needs npm or a vendored bundle in an upstream app, and the template's colours would still need rewriting. Rejected.
3. **Reuse the dashboard sidebar layout for admin.** No new layout, but it is not the look asked for, and the sidebar is built around the current account. Rejected.

## Design

- `Layouts.admin` attrs: `flash` (required), `current_scope` (required), `title` (required, shown in the title band), `active` (the key of the current nav item, default `nil`). Slots: `inner_block` (required), `actions` (optional, right of the title).
- Nav items come from `config :goodbase_web, :admin_nav`, a keyword list of `key: [label: "...", path: "..."]`. The default, set in `config/config.exs`, is `debug_log`. Keyword config merges by key, so a user app's `config :goodbase_web, :admin_nav, billing: [label: "Billing", path: "/admin/billing"]` adds an item after the defaults without restating them.
- The nav also holds a "Back to app" link to `/dashboard`, the theme toggle, and a profile menu showing the user's email initial with Settings and Sign out.
- Below `md`, the links and profile entries collapse into a panel opened by a menu button.
- The content column is `max-w-7xl`, wide enough for the debug log table.

## Left to the builder

- Exact classes and spacing, following the template.
- Test shape. Existing LiveView tests for the debug log pages must keep passing, and the layout needs tests for the nav items, the active item and the config extension point.
