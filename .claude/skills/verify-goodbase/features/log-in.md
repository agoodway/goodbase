---
paths:
  - "app/apps/goodbase_web/lib/goodbase_web/live/user_live/login.ex"
  - "app/apps/goodbase_web/lib/goodbase_web/controllers/user_session_controller.ex"
  - "app/apps/goodbase_web/lib/goodbase_web/user_auth.ex"
  - "app/apps/goodbase_web/lib/goodbase_web/login_methods.ex"
  - "app/apps/goodbase/lib/goodbase/accounts/**"
---

# Log in

A registered user signs in with their password or with a one-time link sent by email, sees who they are signed in as, and signs out. Pages that need a user send a signed-out visitor to the log-in page.

## Sub-features

- `log-in-password` signs in with email and password.
- `log-in-magic-link` signs in through a link emailed to the user.
- `log-in-wrong-password` refuses a wrong password without signing in.
- `log-out` ends the session.
- `log-in-required` sends a signed-out visitor from a protected page to the log-in page.

## How to get to it (user POV)

- Choose `Log in` in the top menu of any page.
- Open `/users/log-in`.
- Open a protected page such as `/dashboard` while signed out.
- Choose `Log out` in the top menu while signed in.

## Driving it with scripts/ui

Preconditions:

- Baseline state, signed out: `$S/ui reset` prints `signed out: cookies cleared`.

- **Open the form.** Run `$S/ui goto /` and `$S/ui click 'role=navigation[name="Account"] >> role=link[name="Log in"]'`, which prints a URL ending in `/users/log-in`. `$S/ui count '#login_form_password'` prints `1`.
- **Password sign-in.** Run `$S/ui fill '#login_form_password input[name="user[email]"]' user@example.com`, `$S/ui fill '#login_form_password input[name="user[password]"]' password1234password1234` and `$S/ui click 'role=button[name="Log in only this time"]'`, which prints `url BASE_URL/`. `$S/ui text '#flash-info'` prints `Welcome back!`, and `$S/ui text 'role=navigation[name="Account"]'` prints `user@example.com` on its first line and contains `Log out`.
- **Session holds.** Run `$S/ui goto /users/settings`. It prints `status 200` and a URL ending in `/users/settings`.
- **Log out.** Run `$S/ui goto /` and `$S/ui click 'role=link[name="Log out"]'`, which prints `url BASE_URL/`. `$S/ui text '#flash-info'` prints `Logged out successfully.` and `$S/ui text 'role=navigation[name="Account"]'` prints `Register` and `Log in`, one per line.
- **Protected page while signed out.** Run `$S/ui goto /dashboard`. It prints a URL ending in `/users/log-in`. `$S/ui text '#flash-error'` prints `You must log in to access this page.` and `$S/ui count '#flash-info'` prints `0`.
- **Wrong password.** Run `$S/ui goto /users/log-in`, `$S/ui fill '#login_form_password input[name="user[email]"]' user@example.com`, `$S/ui fill '#login_form_password input[name="user[password]"]' wrong-password-000000` and `$S/ui click 'role=button[name="Log in only this time"]'`, which prints a URL ending in `/users/log-in`. `$S/ui text '#flash-error'` prints `Invalid email or password` and `$S/ui text 'role=navigation[name="Account"]'` prints `Register` and `Log in`.
- **Magic link.** Run `$S/ui reset`, `$S/ui goto /users/log-in`, `$S/ui fill '#login_form_magic input[name="user[email]"]' user@example.com` and `$S/ui click 'role=button[name="Log in with email"]'`. `$S/ui text '#flash-info'` prints `If your email is in our system, you will receive instructions for logging in shortly.` and `$S/mail user@example.com 'Log in instructions'` prints `subject: Log in instructions` first. Run `LINK=$($S/mail-link user@example.com)` and `$S/ui goto "$LINK"`. `$S/ui text 'role=heading[level=1]'` prints `Welcome user@example.com`. Run `$S/ui click 'role=button[name="Log me in only this time"]'`, which prints `url BASE_URL/`. `$S/ui text '#flash-info'` prints `Welcome back!` and `$S/ui text 'role=navigation[name="Account"]'` prints `user@example.com` on its first line.
- **Link works once.** Run `$S/ui reset` and `$S/ui goto "$LINK"`. It prints a URL ending in `/users/log-in`, and `$S/ui text '#flash-error'` prints `Magic link is invalid or it has expired.`
- **Proof.** Right after **Password sign-in** run `$S/ui snapshot log-in/01-signed-in.aria.txt` and `$S/ui screenshot log-in/01-signed-in.png`; after **Log out**, the same two commands with `02-signed-out`; after **Magic link**, with `03-magic-link`.

## Gotchas

- A visitor who was sent to the log-in page from a protected page returns to that page after signing in, not to `/`. After the **Protected page while signed out** step that page is the dashboard, which has no top menu, so `user@example.com` and `Log out` are not there to assert. `$S/ui reset` forgets the page.
- The signed-out home page has two `Log in` links, one in the top menu and one in the page. Scope the link to `role=navigation[name="Account"]`.
- The log-in page has two forms that both hold an `Email` field. Always scope a field by its form id, `#login_form_magic` or `#login_form_password`.
- The magic-link page for a confirmed user has its own buttons, `Keep me logged in on this device` and `Log me in only this time`. An unconfirmed user sees `Confirm and stay logged in` and `Confirm and log in only this time`.
- The password form has two submit buttons. `Log in and stay logged in` also sets a remember-me cookie; `$S/ui reset` clears it.
- `mail-link` reads the newest email to the address, so sign in right after sending.
- Links in emails start with `BASE_URL` (`http://localhost:<port>`). `ui goto` accepts them as they are. Using `127.0.0.1` in place of `localhost` loses the session cookie.
- The magic-link form answers with the same message for an unknown email, so that message alone proves nothing. Check the mailbox.
