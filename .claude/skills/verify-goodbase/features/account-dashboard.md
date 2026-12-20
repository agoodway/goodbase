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

- Baseline state, signed in as `user@example.com` (password recipe in [log in](./log-in.md)).

- **Default account.** Run `$S/ui goto /dashboard`. It prints `status 200`, a URL of the form `/dashboard/accounts/<slug>` (`acme-corp` for the seed user), and title `Dashboard · GoodBase`. `$S/ui text '#dashboard-account-name'` prints `Acme Corp` on a fresh sign-in.
- **Open the switcher.** Run `$S/ui click 'role=button[name="Acme Corp Switch account"]'`. Links `Acme Corp` and `Globex Industries` appear under `Your Accounts`.
- **Switch.** Run `$S/ui click 'role=link[name="Globex Industries"]'`. The URL changes to `/dashboard/accounts/globex-industries` and `$S/ui text '#dashboard-account-name'` prints `Globex Industries`.
- **Choice is remembered.** Run `$S/ui goto /dashboard`. The heading still reads `Globex Industries`.
- **Sidebar entry.** Run `$S/ui click 'role=link[name="GoodBase"]'`. The URL is again a `/dashboard/accounts/<slug>` page with `#dashboard` present.
- **Foreign account.** Run `$S/ui goto /dashboard/accounts/no-such-account`. The final URL is the dashboard of one of the user's own accounts, never the requested id.
- **No accounts.** Register and confirm a second user ([register](./register.md)), then run `$S/ui goto /dashboard`. The final URL is `BASE_URL/` and `$S/ui text 'role=alert'` contains `You don't have access to any accounts.`
- **Signed out.** Run `$S/ui reset` and `$S/ui goto /dashboard`. The final URL ends in `/users/log-in`.
- **Proof.** Snapshot and screenshot the dashboard before the switch, with the switcher open, and after the switch, into `account-dashboard/`. Save the `text '#dashboard-account-name'` outputs.

## Gotchas

- The switcher button's accessible name includes the current account: `Acme Corp Switch account` becomes `Globex Industries Switch account` after switching.
- The last account opened is remembered in the session, so `/dashboard` shows `Acme Corp` only on a fresh sign-in. Start from `$S/ui reset` when the default matters.
- With the switcher open, `Acme Corp` matches both the heading and a link. Use `role=link[name="..."]`.
- The dashboard has its own layout and no top menu. `Settings` is in both the sidebar and the user menu, so `role=link[name="Settings"]` matches twice. A superadmin reaches the debug log from the user menu (`#dashboard-debug-log-link`).
