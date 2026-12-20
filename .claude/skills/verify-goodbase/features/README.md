# Goodbase verification map

This directory is the maintained source for verifying the user-facing behaviour of Goodbase. Read this index before driving the app, then use the matching feature file as the recipe. Launch, doctor, evidence and cleanup are in [`../SKILL.md`](../SKILL.md).

## Baseline preconditions

- The instance was started by `$S/launch` in this run and `$S/doctor` prints `doctor: healthy`.
- The database holds only the seed data: user `user@example.com` (password `password1234password1234`, confirmed, superadmin) with accounts `Acme Corp` (owner) and `Globex Industries` (owner).
- The browser is signed out: run `$S/ui reset` before each feature.
- `RUN_DIR` is the run folder that `launch` printed. `ui snapshot` and `ui screenshot` resolve relative paths against it.

## Driving conventions

- Treat every command as literal. Keep quoted selectors unchanged.
- Run browser actions through `$S/ui`. Prefer DOM ids and roles with accessible names.
- Call the JSON API, the OAuth endpoints and the MCP endpoint with `curl` against `BASE_URL`. Keep tokens, codes and keys in shell variables and out of the evidence.
- A recipe that needs a second user creates one through [register](./register.md); never insert rows.
- Mutations stay in the run's disposable database, so nothing needs restoring. A feature that depends on a clean state says so in its preconditions.

## Proof and skip reporting

- Capture the user action and the resulting state, not only the final screen.
- UI proof includes an ARIA snapshot and a screenshot of the resulting page.
- Mutation proof includes a second view of the stored value: another page, the mailbox, or a read-only `psql` query.
- Record the feature ID (the file name without `.md`), entry point, result and artifact files in `run.md`.
- Report an unreachable path with the attempted command and the unmet precondition. Never report a skipped entry point as verified through a different path.

## Feature entry contract

Each feature file starts with an H1 title and one paragraph describing the user-visible behaviour. It then uses exactly four H2 sections in this order.

1. `Sub-features` lists short IDs with one line for each behaviour.
2. `How to get to it (user POV)` lists every user entry point.
3. `Driving it with scripts/ui` starts with `Preconditions:` and uses labelled bullets that pair each user action with an exact command and observable result.
4. `Gotchas` lists traps that can waste or invalidate a verification run.

Keep implementation details out of the map. Name only user paths, stable handles, required state, commands and observable proof.

## Features

- [Log in](./log-in.md) covers password and magic-link sign-in, sign-out, and the redirect of signed-out visitors.
- [Register](./register.md) covers sign-up by email, the confirmation email, and the first sign-in.
- [Account dashboard](./account-dashboard.md) covers the default account redirect, switching accounts, and users without accounts.
- [Account users](./account-users.md) covers listing, adding, removing and changing the roles of the members of an account.
- [Impersonation](./impersonation.md) covers acting as another member of an account, superadmin impersonation from `/admin/users`, the banner and stopping, and the actions refused while acting.
- [JSON API](./api.md) covers OAuth and service account key authentication, the identity endpoint, the OpenAPI document, Swagger UI and CORS.
- [Service accounts](./service-accounts.md) covers creating a service account, its permissions, its API keys shown once, pausing and revoking.
- [Account roles](./account-roles.md) covers listing, creating, editing and deleting roles, and the locked Owner role.
- [OAuth and MCP](./oauth-mcp.md) covers client registration, the consent screen, tokens, and tool calls on an account's MCP endpoint.
- [Notifications](./notifications.md) covers the header bell, the Notifications page, per-kind notification settings, the digest schedule, notification email and one-click unsubscribe.
- [Debug log](./debug-log.md) covers the superadmin screens: capture of an unhandled error, filters, the entry page, and who is refused.
- [Command palette](./command-palette.md) covers the signed-in ⌘K / Ctrl+K palette across app, dashboard, and admin layouts, filtering, keyboard navigation, account switching, admin jumps, and sign-out.

## Not mapped yet

- User settings at `/users/settings` (change email, set or change password).
- LiveDashboard at `/dev/dashboard`.
