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

- Baseline state, signed out (`$S/ui reset`).
- No user has the email `new-user@example.com`. Use another address when a previous feature in this run registered it.

- **Open the form.** Run `$S/ui goto /` and `$S/ui click 'role=link[name="Register"]'`. The URL ends in `/users/register` and `$S/ui count '#registration_form'` prints `1`.
- **Submit.** Run `$S/ui fill '#registration_form input[name="user[email]"]' new-user@example.com` and `$S/ui click 'role=button[name="Create an account"]'`. The URL ends in `/users/log-in` and `$S/ui text 'role=alert'` names `new-user@example.com`.
- **Read the email.** Run `$S/ui goto /dev/mailbox`. The page shows subject `Confirmation instructions` and recipient `new-user@example.com`. Run `LINK=$($S/ui attr 'role=link[name*="/users/log-in/"]' href)`.
- **Confirm.** Run `$S/ui goto "$LINK"`. The heading reads `Welcome new-user@example.com`. Run `$S/ui click 'role=button[name="Confirm and log in only this time"]'`. `$S/ui text 'role=alert'` contains `User confirmed successfully.` and the top menu shows `new-user@example.com`.
- **Stored state.** Run `psql -h localhost -U postgres -Atc "select confirmed_at is not null, superadmin from users where email='new-user@example.com'" "$DB"` with `PGPASSWORD=postgres`. It prints `t|f`.
- **Signed-in visitor.** Still signed in, run `$S/ui goto /users/register`. The final URL is `BASE_URL/`, not the form.
- **Duplicate email.** Run `$S/ui reset`, open `/users/register`, fill `user@example.com` and click `Create an account`. The URL still ends in `/users/register` and the form shows `has already been taken`.
- **Proof.** Snapshot and screenshot the mailbox page and the page after confirmation into `register/`. Save the `psql` output as `register/<nn>-user-row.txt`.

## Gotchas

- Registration never asks for a password. A new user can only sign in by magic link until they set a password in settings.
- A new user belongs to no account, so `/dashboard` sends them to `/` with `You don't have access to any accounts.` That is expected, see [account dashboard](./account-dashboard.md).
- The confirmation link is single-use.
- `/dev/mailbox` keeps every email of the instance. Match the recipient before taking a link.
