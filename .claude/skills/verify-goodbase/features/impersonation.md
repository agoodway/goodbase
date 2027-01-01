---
paths:
  - "app/apps/goodbase_web/lib/goodbase_web/controllers/impersonation_controller.ex"
  - "app/apps/goodbase_web/lib/goodbase_web/impersonating.ex"
  - "app/apps/goodbase_web/lib/goodbase_web/live/admin/users_live/**"
---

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

- Baseline state on a fresh `launch`: `$S/sql "select count(*) from users"` prints `1`.
- A member to act as: `eval "$($S/add-member second@example.com acme-corp Member)"` sets `MEMBERSHIP_ID` and `USER_ID` for `second@example.com`. Run `SECOND=$MEMBERSHIP_ID SECOND_USER=$USER_ID`.
- Signed in as `user@example.com`, owner of both accounts and superadmin, within the last 10 minutes: `$S/sign-in user@example.com` prints `sign-in: signed in as user@example.com`.

- **Action shows.** Run `$S/ui goto /dashboard/accounts/acme-corp/users` and `$S/ui click 'role=button[name="Actions for second@example.com"]'`. `$S/ui count "#impersonate-$SECOND"` prints `1` and `$S/ui count '[id^=impersonate-]'` prints `1`: the owner's own row has none.
- **Account start.** Run `$S/ui click "#impersonate-$SECOND"`. `$S/ui text '#confirm-impersonate-user'` contains `Act as second@example.com for up to 60 minutes.` Run `$S/ui click '#confirm-impersonate-user-confirm'` and `$S/ui wait '#impersonation-target'`. `$S/ui url` ends in `/dashboard/accounts/acme-corp`, `$S/ui text '#flash-info'` prints `You're now acting as second@example.com.`, `$S/ui text '#impersonation-target'` prints `second@example.com` and `$S/ui text '#impersonation-time-left'` prints `60 minutes left`.
- **Acting as the target.** `$S/ui count 'role=link[name="Roles"]'`, `$S/ui count 'role=link[name="Service accounts"]'` and `$S/ui count 'role=link[name="Settings"]'` each print `0`, and `$S/ui text 'role=button[name="Your account"]'` prints `second@example.com`. Run `$S/ui goto /dashboard/accounts/acme-corp/users`. `$S/ui count '#add-account-user'` and `$S/ui count '[id^=member-actions-]'` each print `0`.
- **No service accounts.** Run `$S/ui goto /dashboard/accounts/acme-corp/service-accounts`. It prints a URL ending in `/dashboard/accounts/acme-corp`, and `$S/ui text '#flash-error'` prints `Unavailable while impersonating.` `$S/ui goto /dashboard/accounts/acme-corp/service-accounts/new` gives the same URL and flash.
- **Scoped.** Run `$S/ui goto /dashboard/accounts/globex-industries`. `$S/ui count '#impersonation-chip'` prints `0` and `$S/ui count 'role=link[name="Roles"]'` prints `1`. Run `$S/ui goto /dashboard/accounts/acme-corp`; `$S/ui count '#impersonation-chip'` prints `1`.
- **Account stop.** Run `$S/ui click '#stop-impersonating'`, which prints a URL ending in `/dashboard/accounts/acme-corp`. `$S/ui text '#flash-info'` prints `You're acting as yourself again.` and `$S/ui count '#impersonation-chip'` prints `0`.
- **Installation start.** Run `$S/ui goto /admin/users`, which prints `status 200`. `$S/ui text '#admin-users'` contains `second@example.com` and `SUPERADMIN`. Run `OWNER_USER=$($S/sql "select id from users where email = 'user@example.com'")`; `$S/ui count "#impersonate-$OWNER_USER"` prints `0`. Run `$S/ui click "#impersonate-$SECOND_USER"`, `$S/ui click '#confirm-impersonate-user-confirm'` and `$S/ui wait '#impersonation-target'`. `$S/ui url` ends in `/dashboard/accounts/acme-corp`, the target's only account, and `$S/ui text '#impersonation-target'` prints `second@example.com`.
- **Installation refusals.** Run `$S/ui goto /users/settings`. It prints a URL ending in `/dashboard/accounts/acme-corp`, and `$S/ui text '#flash-error'` prints `Unavailable while impersonating.` Run `$S/ui goto /dashboard/accounts/globex-industries`. It prints a URL ending in `/dashboard/accounts/acme-corp`, and `$S/ui text '#flash-error'` prints `Unable to access this account.` `$S/ui goto /admin/users` prints `status 404`.
- **Installation stop.** Run `$S/ui goto /dashboard/accounts/acme-corp` and `$S/ui click '#stop-impersonating'`, which prints a URL ending in `/admin/users`. `$S/ui text '#flash-info'` prints `You're acting as yourself again.`
- **Side effect.** `$S/sql "select kind, target_user_id = '$SECOND_USER', ended_at is not null, end_reason from impersonations order by started_at"` prints `account|t|t|stopped` and `installation|t|t|stopped`, one per line.
- **Not a superadmin.** Run `$S/sign-in second@example.com`. `$S/ui goto /admin/users` prints `status 404`.
- **Escalation.** Run `eval "$($S/add-member admin@example.com acme-corp Admin)"`, `$S/sign-in admin@example.com` and `$S/ui goto /dashboard/accounts/acme-corp/users`. `$S/ui count 'role=button[name="Actions for user@example.com"]'` prints `0`, so the owner's row offers no Impersonate, while `$S/ui count "#impersonate-$SECOND"` prints `1`.
- **Stale login.** Run `$S/sign-in user@example.com`, then `sleep 610`. Run `$S/ui goto /dashboard/accounts/acme-corp/users`, `$S/ui click 'role=button[name="Actions for second@example.com"]'`, `$S/ui click "#impersonate-$SECOND"` and `$S/ui click '#confirm-impersonate-user-confirm'`. `$S/ui url` ends in `/users/log-in` and `$S/ui text '#flash-error'` prints `Log in again to impersonate a user.` The email field already holds the address and is read-only: `$S/ui attr '#login_form_password_email' value` prints `user@example.com` and `$S/ui count '#login_form_password_email[readonly]'` prints `1`. Run `$S/ui fill '#login_form_password input[name="user[password]"]' password1234password1234` and `$S/ui click 'role=button[name="Log in only this time"]'`, which prints a URL ending in `/dashboard/accounts/acme-corp/users`, the page the start came from. `$S/sql "select count(*) from impersonations"` still prints `2`.
- **Proof.** After **Action shows**, run `$S/ui screenshot impersonation/01-action.png`. With the dialog open in **Account start**, run `$S/ui screenshot impersonation/02-dialog.png`. After **Account start**, run `$S/ui snapshot impersonation/03-chip.aria.txt` and `$S/ui screenshot impersonation/03-chip.png`. After **Installation refusals**, run `$S/ui screenshot impersonation/04-refused.png`. After **Installation stop**, run `$S/ui screenshot impersonation/05-admin-users.png`. Save the **Side effect** output by running its command again with ` > "$RUN_DIR/impersonation/06-rows.txt"` appended.

## Gotchas

- The account Users page buttons use the membership id (`#impersonate-$SECOND`); the admin page uses the user id (`#impersonate-$SECOND_USER`).
- Starting needs a recent login. A browser session older than 10 minutes is sent to log in again; this is expected, not a failure. `sign-in` makes a fresh login, so run it again before starting when a run has been going for a while.
- The seed user is a superadmin, and superadmins can't be impersonated, so only a registered second user can be a target.
- The chip is in the top bar, not a flash. Below 640px wide it shows only the eye icon and ✕, so `#impersonation-target` and `#impersonation-time-left` read empty there; drive at desktop width. During an account impersonation it shows only inside that account; its absence on another account is expected. Logging out also ends the impersonation.
- Non-superadmins get a 404 at `/admin`, and so does a superadmin while impersonating. Assert the status `ui goto` prints.
- The start is a form post after the dialog; wait for the navigation before reading the chip.
