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

- Baseline state (`$S/ui reset`).

- **Signed-out absence.** Run `$S/ui goto /`. Confirm `$S/ui count '#command-palette-root'` prints `0`. Run `$S/ui press 'Control+k'`. Confirm `$S/ui count '#command-palette-dialog'` prints `0`.
- **Sign in.** Sign in as `user@example.com` (password recipe in [log in](./log-in.md)).
- **App layout shortcut & navigation.** Run `$S/ui goto /`. Run `$S/ui press 'Control+k'` and `$S/ui wait '#command-palette-dialog'`. Snapshot `command-palette/01-app-open.aria.txt` and screenshot `command-palette/01-app-open.png`. Filter by typing into `#command-palette-input` (`$S/ui fill '#command-palette-input' 'Settings'`), then press Enter (`$S/ui press 'Enter'`). Confirm `$S/ui url` ends in `/users/settings` and `#command-palette-dialog` is gone (`$S/ui count '#command-palette-dialog'` prints `0`).
- **Dashboard trigger, keyboard, and Escape.** Run `$S/ui goto /dashboard` (lands on `/dashboard/accounts/acme-corp`). Click `#dashboard-command-palette-trigger` and `$S/ui wait '#command-palette-dialog'`. Snapshot `command-palette/02-dashboard-open.aria.txt` and screenshot `command-palette/02-dashboard-open.png`. Press `ArrowDown`, then `ArrowUp`, then `Escape`; confirm `#command-palette-dialog` is gone (`$S/ui gone '#command-palette-dialog'`).
- **Switch account from palette.** Press `Control+k`, wait for `#command-palette-dialog`, fill `#command-palette-input` with `Globex`, wait for `role=option[name="Switch to Globex Industries"]`, and click it. Confirm `$S/ui url` ends in `/dashboard/accounts/globex-industries` and `$S/ui text '#dashboard-account-name'` prints `Globex Industries`. Snapshot `command-palette/03-switched-account.aria.txt` and screenshot `command-palette/03-switched-account.png`.
- **Admin trigger & superadmin nav entries.** Press `Control+k`, wait for `#command-palette-dialog`, fill `#command-palette-input` with `Debug log`, and click `role=option[name*="Debug log"]`. Confirm `$S/ui url` ends in `/admin/debug-log`. Click `#admin-command-palette-trigger`, wait for `#command-palette-dialog`, snapshot `command-palette/04-admin-open.aria.txt` and screenshot `command-palette/04-admin-open.png`. Press `Escape`.
- **Sign out from palette.** Press `Control+k`, wait for `#command-palette-dialog`, fill `#command-palette-input` with `Sign out`, and click `role=option[name="Sign out"]`. Confirm `$S/ui goto /dashboard` redirects to `/users/log-in` and `$S/ui count '#command-palette-root'` prints `0`. Snapshot `command-palette/05-signed-out.aria.txt` and screenshot `command-palette/05-signed-out.png`.

## Gotchas

- Headless Chromium on Linux uses `Control+k`, not `Meta+k`.
- Input filtering is debounced by ~150 ms; wait for the expected `role=option[name="..."]` before pressing Enter or clicking.
- Switching accounts performs a full HTTP navigation so the session updates its remembered account; `Sign out` submits a `DELETE` form to `/users/log-out`.
- While impersonating another user, `Settings` and `Admin` entries are intentionally omitted from the built-in provider.
