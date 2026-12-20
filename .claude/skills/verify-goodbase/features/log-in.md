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

- Baseline state, signed out (`$S/ui reset`).

- **Open the form.** Open the home page and choose `Log in`. Run `$S/ui goto /` and `$S/ui click 'role=link[name="Log in"]'`. The URL ends in `/users/log-in` and `$S/ui count '#login_form_password'` prints `1`.
- **Password sign-in.** Enter the seed credentials and submit. Run `$S/ui fill '#login_form_password input[name="user[email]"]' user@example.com`, `$S/ui fill '#login_form_password input[name="user[password]"]' password1234password1234`, and `$S/ui click 'role=button[name="Log in only this time"]'`. The URL is `BASE_URL/`, `$S/ui text 'role=alert'` contains `Welcome back!`, and the top menu shows `user@example.com` and a `Log out` link.
- **Session holds.** Open a protected page. Run `$S/ui goto /users/settings`. It prints `status 200` and a URL ending in `/users/settings`.
- **Log out.** Choose `Log out`. Run `$S/ui goto /` and `$S/ui click 'role=link[name="Log out"]'`. `$S/ui text 'role=alert'` contains `Logged out successfully.` and the top menu shows `Register` and `Log in`.
- **Protected page while signed out.** Run `$S/ui goto /dashboard`. The final URL ends in `/users/log-in` and `$S/ui text 'role=alert'` prints `You must log in to access this page.`
- **Wrong password.** On `/users/log-in`, fill the password form with `user@example.com` and `wrong-password-000000`, then click `role=button[name="Log in only this time"]`. The URL still ends in `/users/log-in`, `$S/ui text 'role=alert'` contains `Invalid email or password`, and the top menu still shows `Log in`.
- **Magic link.** Run `$S/ui reset` and `$S/ui goto /users/log-in`, then run `$S/ui fill '#login_form_magic input[name="user[email]"]' user@example.com` and `$S/ui click 'role=button[name*="Log in with email"]'`. Then read the email: `$S/ui goto /dev/mailbox`, `LINK=$($S/ui attr 'role=link[name*="/users/log-in/"]' href)`, `$S/ui goto "$LINK"`. The page heading reads `Welcome user@example.com`. Run `$S/ui click 'role=button[name="Log me in only this time"]'`. `$S/ui text 'role=alert'` contains `Welcome back!` and the top menu shows `user@example.com`.
- **Proof.** After each sign-in and after log-out, run `$S/ui snapshot log-in/<nn>-<state>.aria.txt` and `$S/ui screenshot log-in/<nn>-<state>.png`. The artifacts show the menu in the signed-in or signed-out state.

## Gotchas

- A visitor who was sent to the log-in page from a protected page returns to that page after signing in, not to `/`. After the **Protected page while signed out** step that page is the dashboard, which has no top menu, so `user@example.com` and `Log out` are not there to assert. `$S/ui reset` forgets the page.
- The log-in page has two forms that both hold an `Email` field. Always scope a field by its form id, `#login_form_magic` or `#login_form_password`.
- The magic-link page for a confirmed user has its own buttons, `Keep me logged in on this device` and `Log me in only this time`. An unconfirmed user sees `Confirm and stay logged in` and `Confirm and log in only this time`.
- The password form has two submit buttons. `Log in and stay logged in` also sets a remember-me cookie; `$S/ui reset` clears it.
- `/dev/mailbox` opens the newest message. When several were sent in one run, pick the link by the newest message, or sign in right after sending.
- Links in emails start with `BASE_URL` (`http://localhost:<port>`). `ui goto` accepts them as they are. Using `127.0.0.1` in place of `localhost` loses the session cookie.
- A magic link works once. Reusing it shows `Magic link is invalid or it has expired.`
- The magic-link form answers with the same message for an unknown email, so that message alone proves nothing. Check the mailbox.
