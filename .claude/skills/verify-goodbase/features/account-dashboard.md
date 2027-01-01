---
paths:
  - "app/apps/goodbase_web/lib/goodbase_web/live/dashboard_live.ex"
  - "app/apps/goodbase_web/lib/goodbase_web/controllers/dashboard_redirect_controller.ex"
  - "app/apps/goodbase_web/lib/goodbase_web/account_on_mount.ex"
---

# Account dashboard

A signed-in user lands on the dashboard of one of their accounts, sees that account's name, and switches between the accounts they belong to. A user without accounts is told so.

## Sub-features

- `dashboard-default` sends `/dashboard` to the dashboard of one of the user's accounts.
- `dashboard-switch` changes account from the switcher and shows the other account.
- `dashboard-foreign-account` keeps a user out of an account they do not belong to.
- `dashboard-no-accounts` tells a user without accounts that they have none.
- `dashboard-signed-out` sends a signed-out visitor to the log-in page.

## How to get to it (user POV)

- Open `/dashboard` while signed in.
- Choose the `GoodBase` logo in the dashboard sidebar.
- Choose `Dashboard` in the dashboard sidebar.
- Open `/dashboard/accounts/<account slug>` directly.

## Driving it with scripts/ui

Preconditions:

- Baseline state on a fresh `launch`: `$S/sql "select count(*) from users"` prints `1`.
- Signed in as the seed user: `$S/sign-in user@example.com` prints `sign-in: signed in as user@example.com`.

- **Default account.** Run `$S/ui goto /dashboard`. It prints `status 200`, a URL ending in `/dashboard/accounts/acme-corp`, and `title Dashboard · GoodBase`. `$S/ui text '#dashboard-account-name'` prints `Acme Corp`.
- **Open the switcher.** Run `$S/ui click 'role=button[name="Switch account"]'`. `$S/ui count 'role=link[name="Globex Industries"]'` prints `1`.
- **Switch.** Run `$S/ui click 'role=link[name="Globex Industries"]'`, which prints a URL ending in `/dashboard/accounts/globex-industries`. `$S/ui text '#dashboard-account-name'` prints `Globex Industries`.
- **Choice is remembered.** Run `$S/ui goto /dashboard`. It prints a URL ending in `/dashboard/accounts/globex-industries`, and `$S/ui text '#dashboard-account-name'` prints `Globex Industries`.
- **Sidebar entry.** Run `$S/ui click 'role=link[name="GoodBase Dashboard"]'`, which prints a URL ending in `/dashboard/accounts/globex-industries`. `$S/ui count '#dashboard'` prints `1`.
- **Foreign account.** Run `$S/ui goto /dashboard/accounts/no-such-account`. It prints a URL ending in `/dashboard/accounts/globex-industries`, never the requested slug, and `$S/ui text '#flash-error'` prints `Unable to access this account.`
- **No accounts.** Run `$S/ui reset`, then the **Open the form**, **Submit**, **Read the email** and **Confirm** steps of [register](./register.md) as written. They leave the browser signed in as `new-user@example.com`, who belongs to no account. Run `$S/ui goto /dashboard`. It prints `url BASE_URL/`, and `$S/ui text '#flash-error'` prints `You don't have access to any accounts. Please contact support.`
- **Signed out.** Run `$S/ui reset` and `$S/ui goto /dashboard`. It prints a URL ending in `/users/log-in`.
- **Proof.** Right after **Default account**, run `$S/ui snapshot account-dashboard/01-acme.aria.txt` and `$S/ui screenshot account-dashboard/01-acme.png`; after **Open the switcher**, the same two commands with `02-switcher`; after **Switch**, with `03-globex`. Save each `text '#dashboard-account-name'` output with ` >> "$RUN_DIR/account-dashboard/04-names.txt"` appended.

## Gotchas

- The switcher sits at the foot of the sidebar and shows only when the user has two or more accounts. Its button is named `Switch account`; the current account's name is its text.
- Dev pages load Tidewave's toolbar from tidewave.ai, and where it loads it covers the switcher, so a click times out. `launch` starts the browsers with tidewave.ai unresolvable; a browser you start yourself does not.
- The last account opened is remembered in the session, so `/dashboard` shows `Acme Corp` only on a fresh sign-in. Start from `$S/ui reset` when the default matters.
- With the switcher open, an account name matches both the heading and a link. Use `role=link[name="..."]`.
- The dashboard has its own layout and no top menu. `Settings` is in both the sidebar and the user menu, so `role=link[name="Settings"]` matches twice. A superadmin reaches the debug log from the user menu (`#dashboard-debug-log-link`).
