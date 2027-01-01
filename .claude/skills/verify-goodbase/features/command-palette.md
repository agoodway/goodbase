---
paths:
  - "app/apps/goodbase_web/lib/goodbase_web/command_palette.ex"
  - "app/apps/goodbase_web/lib/goodbase_web/command_palette/**"
  - "app/apps/goodbase_web/lib/goodbase_web/live/command_palette_live.ex"
---

# Command palette

A signed-in user opens a ⌘K / Ctrl+K command palette on any page (`app`, `dashboard`, and `admin` layouts), filters commands by typing, navigates with keyboard or clicks, switches accounts, jumps to admin screens (for superadmins), and signs out. Signed-out visitors see no palette.

## Sub-features

- `palette-signed-out` renders no command palette or trigger on signed-out pages.
- `palette-app-layout` opens on the signed-in home page (`/`) with Ctrl+K / ⌘K and navigates via full redirect from a controller-rendered page.
- `palette-dashboard-layout` opens on `/dashboard/accounts/<slug>` from `#dashboard-command-palette-trigger` or Ctrl+K / ⌘K, closes with Esc or clicking outside, and filters commands.
- `palette-keyboard-and-focus` highlights entries with ArrowDown / ArrowUp, runs the highlighted entry on Enter, and returns focus to the opener on Escape.
- `palette-switch-account` switches to the user's other account from the palette and remembers it on `/dashboard`.
- `palette-admin-layout` opens on `/admin/debug-log` from `#admin-command-palette-trigger` or Ctrl+K / ⌘K and lists `:admin_nav` items for superadmins.
- `palette-sign-out` signs the user out via the `Sign out` entry.

## How to get to it (user POV)

- Press `Control+k` (Linux/Windows) or `Meta+k` (macOS) on any signed-in page (`app`, `dashboard`, or `admin` layout).
- Click the search button `#dashboard-command-palette-trigger` in the dashboard top bar.
- Click the search button `#admin-command-palette-trigger` in the admin nav bar.

## Driving it with scripts/ui

Preconditions:

- Baseline state on a fresh `launch`, signed out: `$S/ui reset` prints `signed out: cookies cleared`.

- **Signed-out absence.** Run `$S/ui goto /`. `$S/ui count '#command-palette-root'` prints `0`. Run `$S/ui press 'Control+k'`; `$S/ui count '#command-palette-dialog'` prints `0`.
- **Sign in.** `$S/sign-in user@example.com` prints `sign-in: signed in as user@example.com`.
- **App layout shortcut and navigation.** Run `$S/ui goto /`, `$S/ui press 'Control+k'` and `$S/ui wait '#command-palette-dialog'`, which exits 0. Run `$S/ui snapshot command-palette/01-app-open.aria.txt` and `$S/ui screenshot command-palette/01-app-open.png`. Run `$S/ui fill '#command-palette-input' Settings`, `$S/ui wait 'role=option[name="Settings"][selected=true]'` and `$S/ui press Enter`, which prints a URL ending in `/users/settings`. `$S/ui count '#command-palette-dialog'` prints `0`.
- **Dashboard trigger, keyboard and Escape.** Run `$S/ui goto /dashboard`, which prints a URL ending in `/dashboard/accounts/acme-corp`. Run `$S/ui click '#dashboard-command-palette-trigger'` and `$S/ui wait '#command-palette-dialog'`, then `$S/ui snapshot command-palette/02-dashboard-open.aria.txt` and `$S/ui screenshot command-palette/02-dashboard-open.png`. Run `$S/ui press ArrowDown`, `$S/ui press ArrowUp` and `$S/ui press Escape`. `$S/ui gone '#command-palette-dialog'` exits 0 and `$S/ui count '#command-palette-dialog'` prints `0`.
- **Switch account from the palette.** Run `$S/ui press 'Control+k'`, `$S/ui wait '#command-palette-dialog'`, `$S/ui fill '#command-palette-input' Globex`, `$S/ui wait 'role=option[name="Switch to Globex Industries"]'` and `$S/ui click 'role=option[name="Switch to Globex Industries"]'`, which prints a URL ending in `/dashboard/accounts/globex-industries`. `$S/ui text '#dashboard-account-name'` prints `Globex Industries`. Run `$S/ui snapshot command-palette/03-switched-account.aria.txt` and `$S/ui screenshot command-palette/03-switched-account.png`.
- **Admin trigger and superadmin entries.** Run `$S/ui press 'Control+k'`, `$S/ui wait '#command-palette-dialog'`, `$S/ui fill '#command-palette-input' 'Debug log'`, `$S/ui wait 'role=option[name*="Debug log"]'` and `$S/ui click 'role=option[name*="Debug log"]'`, which prints a URL ending in `/admin/debug-log`. Run `$S/ui click '#admin-command-palette-trigger'` and `$S/ui wait '#command-palette-dialog'`, then `$S/ui snapshot command-palette/04-admin-open.aria.txt` and `$S/ui screenshot command-palette/04-admin-open.png`. Run `$S/ui press Escape`; `$S/ui count '#command-palette-dialog'` prints `0`.
- **Sign out from the palette.** Run `$S/ui press 'Control+k'`, `$S/ui wait '#command-palette-dialog'`, `$S/ui fill '#command-palette-input' 'Sign out'`, `$S/ui wait 'role=option[name="Sign out"]'` and `$S/ui click 'role=option[name="Sign out"]'`, which prints `url BASE_URL/`. `$S/ui goto /dashboard` prints a URL ending in `/users/log-in`, and `$S/ui count '#command-palette-root'` prints `0`. Run `$S/ui snapshot command-palette/05-signed-out.aria.txt` and `$S/ui screenshot command-palette/05-signed-out.png`.

## Gotchas

- Headless Chromium on Linux uses `Control+k`, not `Meta+k`.
- Input filtering is debounced by about 150 ms, so every step waits for the option it chooses before pressing Enter or clicking. `name=` in a role selector matches part of the name, so `role=option[name="Settings"]` matches two options; the recipe adds `[selected=true]` to pick the highlighted one.
- Switching accounts performs a full HTTP navigation so the session updates its remembered account; `Sign out` submits a `DELETE` form to `/users/log-out`.
- While impersonating another user, `Settings` and `Admin` entries are intentionally omitted from the built-in provider.
