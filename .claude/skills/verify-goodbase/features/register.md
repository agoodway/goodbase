---
paths:
  - "app/apps/goodbase_web/lib/goodbase_web/live/user_live/registration.ex"
  - "app/apps/goodbase_web/lib/goodbase_web/live/user_live/confirmation.ex"
  - "app/apps/goodbase_web/lib/goodbase_web/live/user_live/confirm_email.ex"
  - "app/apps/goodbase_web/lib/goodbase_web/registration_conflicts.ex"
  - "app/apps/goodbase/lib/goodbase/accounts/**"
---

# Register

A visitor creates a user with only an email address, receives a confirmation email, and becomes signed in by following its link. A new user has no password, no account, and is not a superadmin.

## Sub-features

- `register-submit` accepts a new email and sends confirmation instructions.
- `register-confirm` confirms the user from the emailed link and signs them in.
- `register-duplicate` refuses an email that is already registered.
- `register-signed-in` sends an already signed-in user away from the form.

## How to get to it (user POV)

- Choose `Register` in the top menu while signed out.
- Choose `Sign up` on the log-in page.
- Open `/users/register`.

## Driving it with scripts/ui

Preconditions:

- Baseline state on a fresh `launch`, signed out: `$S/ui reset` prints `signed out: cookies cleared`.
- No user has the email `new-user@example.com`: `$S/sql "select count(*) from users where email = 'new-user@example.com'"` prints `0`.

- **Open the form.** Run `$S/ui goto /` and `$S/ui click 'role=link[name="Register"]'`, which prints a URL ending in `/users/register`. `$S/ui count '#registration_form'` prints `1`.
- **Submit.** Run `$S/ui fill '#registration_form input[name="user[email]"]' new-user@example.com` and `$S/ui click 'role=button[name="Create an account"]'`, which prints a URL ending in `/users/log-in`. `$S/ui text '#flash-info'` prints `An email was sent to new-user@example.com, please access it to confirm your account.`
- **Read the email.** `$S/mail new-user@example.com 'Confirmation instructions'` prints `subject: Confirmation instructions` first. Run `LINK=$($S/mail-link new-user@example.com)`.
- **Confirm.** Run `$S/ui goto "$LINK"`. `$S/ui text 'role=heading[level=1]'` prints `Welcome new-user@example.com`. Run `$S/ui click 'role=button[name="Confirm and log in only this time"]'`, which prints `url BASE_URL/`. `$S/ui text '#flash-info'` prints `User confirmed successfully.` and `$S/ui text 'role=navigation[name="Account"]'` prints `new-user@example.com` on its first line.
- **Stored state.** `$S/sql "select confirmed_at is not null, superadmin from users where email = 'new-user@example.com'"` prints `t|f`.
- **Signed-in visitor.** Still signed in, run `$S/ui goto /users/register`. It prints `url BASE_URL/`, not the form.
- **Duplicate email.** Run `$S/ui reset`, `$S/ui goto /users/register`, `$S/ui fill '#registration_form input[name="user[email]"]' user@example.com` and `$S/ui click 'role=button[name="Create an account"]'`, which prints a URL still ending in `/users/register`. `$S/ui text '#registration_form'` contains `has already been taken`, `$S/ui count '#flash-info'` prints `0`, and `$S/sql "select count(*) from users where email = 'user@example.com'"` prints `1`.
- **Proof.** After **Read the email**, run `$S/ui goto /dev/mailbox`, `$S/ui snapshot register/01-mailbox.aria.txt` and `$S/ui screenshot register/01-mailbox.png`, then go on with **Confirm**. After **Confirm**, run `$S/ui snapshot register/02-confirmed.aria.txt` and `$S/ui screenshot register/02-confirmed.png`. Save the **Stored state** output with `$S/sql "select confirmed_at is not null, superadmin from users where email = 'new-user@example.com'" > "$RUN_DIR/register/03-user-row.txt"`.

## Gotchas

- Registration never asks for a password. A new user can only sign in by magic link until they set a password in settings.
- A new user belongs to no account, so `/dashboard` sends them to `/` with `You don't have access to any accounts.` That is expected, see [account dashboard](./account-dashboard.md).
- The confirmation link is single-use.
- `/dev/mailbox` keeps every email of the instance. `mail` and `mail-link` match the recipient, and take the newest email to it.
