# Impersonation

A member who may impersonate (Owner and Admin by default) acts as another member of the same account to see what they see there. A superadmin acts as any non-superadmin user, in all of that user's accounts, from the admin Users page. While acting, the top bar of the affected pages shows a warning-tinted chip naming the user, a countdown and a ✕ that stops it, and service accounts stay closed. The impersonation ends on stop, on logout, after 60 minutes, or when the impersonator loses the right to it.

## Sub-features

- `account-start` starts an impersonation from the account Users page after a confirm dialog, and lands on that account's dashboard.
- `account-scoped` applies an account impersonation only inside its account: other accounts and account-less pages act as the real user, with no chip.
- `account-escalation` hides the Impersonate action on members whose roles the impersonator does not fully hold, and on superadmins.
- `installation-start` lets a superadmin impersonate any non-superadmin from `/admin/users`, across all of that user's accounts.
- `installation-denied` closes the admin screens while impersonating and refuses non-superadmins at `/admin/users`.
- `chip-stop` shows the chip in the top bar where the impersonation applies, and its ✕ returns to the impersonator.
- `refused-actions` refuses service accounts for both kinds, and settings, the password change and OAuth consent for the installation kind.
- `stale-login` sends an impersonator whose login is older than 10 minutes to log in again first.

## How to get to it (user POV)

- Choose `Impersonate` on a row of `/dashboard/accounts/<account slug>/users`, then `Impersonate` in the dialog.
- As a superadmin, choose `Users` in the admin sidebar (`/admin/users`), then `Impersonate` on a row and in the dialog.
- Choose the ✕ (`Stop impersonating`) on the chip in the top bar, or log out.

## Driving it with scripts/ui

Preconditions:

- Baseline state, signed in as `user@example.com` ([log in](./log-in.md)) within the last 10 minutes: owner of `acme-corp` and `globex-industries`, and superadmin. A second user, `second@example.com`, added to `acme-corp` with only Member through the add form in [account users](./account-users.md); an unconfirmed user can be impersonated.

- **Action shows.** Run `$S/ui goto /dashboard/accounts/acme-corp/users` and open the row's menu with `$S/ui click 'role=button[name="Actions for second@example.com"]'`. It holds `#impersonate-<membership id>`. There is none for the signed-in user's own row.
- **Account start.** `$S/ui click '#impersonate-<membership id>'`. `#confirm-impersonate-user` opens and reads `Act as second@example.com for up to 60 minutes.` `$S/ui click '#confirm-impersonate-user-confirm'` and `$S/ui wait '#impersonation-target'`. The URL ends in `/dashboard/accounts/acme-corp`, `$S/ui text 'role=alert >> nth=0'` prints `You're now acting as second@example.com.`, `$S/ui text '#impersonation-target'` prints `second@example.com` and `$S/ui text '#impersonation-time-left'` prints `60 minutes left`.
- **Acting as the target.** The sidebar has no Roles, Service accounts or Settings link, the account menu shows `second@example.com`, and `$S/ui goto /dashboard/accounts/acme-corp/users` shows no `#add-account-user` and no row controls.
- **No service accounts.** `$S/ui goto /dashboard/accounts/acme-corp/service-accounts` ends on `/dashboard/accounts/acme-corp` with `$S/ui text 'role=alert >> nth=0'` printing `Unavailable while impersonating.` `/dashboard/accounts/acme-corp/service-accounts/new` does the same.
- **Scoped.** `$S/ui goto /dashboard/accounts/globex-industries` opens Globex as `user@example.com`: `$S/ui count '#impersonation-chip'` prints `0` and the Roles and Settings links are back. Returning to `/dashboard/accounts/acme-corp` shows the chip again.
- **Account stop.** `$S/ui click '#stop-impersonating'`. The URL ends in `/dashboard/accounts/acme-corp`, the flash reads `You're acting as yourself again.` and `$S/ui count '#impersonation-chip'` prints `0`.
- **Installation start.** `$S/ui goto /admin/users`. `#admin-users` lists both users; the `user@example.com` row shows `Superadmin` and has no Impersonate button. `$S/ui click '#impersonate-<second user id>'`, then `$S/ui click '#confirm-impersonate-user-confirm'`. The URL lands on `/dashboard/accounts/acme-corp` (the target's only account) with the chip naming `second@example.com`.
- **Installation refusals.** `$S/ui goto /users/settings` and `$S/ui goto /dashboard/accounts/globex-industries` both end on `/dashboard/accounts/acme-corp`, the first with `Unavailable while impersonating.` and the second with `Unable to access this account.` `$S/ui goto /admin/users` prints `status 404`.
- **Installation stop.** `$S/ui click '#stop-impersonating'` ends on `/admin/users` with `You're acting as yourself again.`
- **Not a superadmin.** Signed in as `second@example.com`, `$S/ui goto /admin/users` prints `status 404`.
- **Escalation.** Signed in as an Admin (give `second@example.com` Admin), the owner's row on the Users page has no `#impersonate-` button.
- **Stale login.** Sign in, wait more than 10 minutes, then start an impersonation. The URL ends in `/users/log-in` with `Log in again to impersonate a user.`; after logging in the browser returns to the page the start came from.
- **Side effect.** Check the run's database: `select kind, target_user_id, started_at, ended_at, end_reason from impersonations order by started_at`. Each start adds a row; each stop sets `ended_at` and `end_reason = 'stopped'`.
- **Proof.** Snapshot and screenshot the Users page with the action, the confirm dialog, the chip in the dashboard top bar, the refused settings page, and `/admin/users`, into `impersonation/`.

## Gotchas

- The account Users page buttons use the membership id (`#impersonate-<membership id>`); the admin page uses the user id (`#impersonate-<user id>`).
- Starting needs a recent login. A browser session older than 10 minutes is sent to log in again; this is expected, not a failure.
- The seed user is a superadmin, and superadmins can't be impersonated, so only a registered second user can be a target.
- The chip is in the top bar, not a flash. Below 640px wide it shows only the eye icon and ✕, so `#impersonation-target` and `#impersonation-time-left` read empty there; drive at desktop width. During an account impersonation it shows only inside that account; its absence on another account is expected. Logging out also ends the impersonation.
- Non-superadmins get a 404 at `/admin`, and so does a superadmin while impersonating. Assert the status `ui goto` prints.
- The start is a form post after the dialog; wait for the navigation before reading the chip.
- A dashboard flash can match `role=alert` twice, so add `>> nth=0`.
