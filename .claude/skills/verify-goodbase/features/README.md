# Goodbase verification map

This directory is the maintained source for verifying the user-facing behaviour of Goodbase. Read this index before driving the app, then use the matching feature file as the recipe. Launch, doctor, evidence and cleanup are in [`../SKILL.md`](../SKILL.md).

## Baseline preconditions

- The instance was started by `$S/launch` in this run and `$S/doctor` prints `doctor: healthy`.
- The database holds only the seed data: user `user@example.com` (password `password1234password1234`, confirmed, superadmin) with accounts `Acme Corp` (owner) and `Globex Industries` (owner). A recipe that registers or changes data assumes it runs first on its instance; run each recipe on its own fresh `launch`.
- The browser is signed out: run `$S/ui reset` before each recipe.
- `RUN_DIR` is the run folder that `launch` printed. `ui snapshot` and `ui screenshot` resolve relative paths against it. Before a recipe's first step, run `mkdir -p "$RUN_DIR/<recipe ID>"`, so its steps can save command output there.
- Shell variables come from the instance: run `. "${VERIFY_RUN_DIR:-$(cat .verify/goodbase/current)}/instance.env"` once, which sets `BASE_URL`, `DB` and `RUN_DIR`.

## People

- Sign in as anyone, the seed user included, with `$S/sign-in <email>`. It signs out, follows an emailed log-in link, and prints `sign-in: signed in as <email>`. Use it in every recipe except [log in](./log-in.md) and [register](./register.md), which drive those pages themselves.
- A second person comes from `eval "$($S/add-member <email> <account slug> <role name>)"`, such as `eval "$($S/add-member second@example.com acme-corp Member)"`. It registers and confirms the address through the sign-up page, signs in as the seed owner and adds the person on the Add user form with that one role, then signs out. It sets `MEMBERSHIP_ID` (their row on the account's Users page) and `USER_ID`. Never insert rows. [Account users](./account-users.md) drives the Add user form itself, because it proves that form.
- After `add-member` the browser is signed out. Sign in as the person with `$S/sign-in <email>`, or as the owner with `$S/sign-in user@example.com`.
- Two people stay signed in at once in two browsers. Put `VERIFY_BROWSER=2` in front of a `ui`, `sign-in` or `add-member` command to run it in the second browser, which has its own cookies, such as `VERIFY_BROWSER=2 $S/sign-in second@example.com`. Use it when a step watches one person's open page while another acts.

## Driving conventions

- Treat every command as literal. Keep quoted selectors unchanged.
- Run browser actions through `$S/ui`. Prefer DOM ids and roles with accessible names. Tick and untick a checkbox with `$S/ui check` and `$S/ui uncheck`; either one leaves a box already in that state as it is. When a fixed element such as the `Support` button covers a control, `$S/ui focus` it and `$S/ui press Enter`.
- Read a flash with `$S/ui text '#flash-info'` or `$S/ui text '#flash-error'`. Never use `role=alert`: the command palette repeats each flash as `#command-palette-flash-info`, so most signed-in pages hold two. Check that no flash appeared with `$S/ui count '#flash-info'` and `$S/ui count '#flash-error'`, each printing `0`.
- Read stored state with `$S/sql "<query>"`, which runs read-only on the run's database and prints rows such as `t|f`.
- Read an email with `$S/mail <address> '<subject>'`, which prints `subject: <subject>` and then the text, and take a link from it with `$S/mail-link <address>`.
- A step that proves an outcome checks that the action reached the server, such as a stored row or a flash, not only text that live validation also shows while typing.
- Call the JSON API, the OAuth endpoints and the MCP endpoint with `curl` against `BASE_URL`. Keep tokens, codes and keys in shell variables and out of the evidence.
- Mutations stay in the run's disposable database, so nothing needs restoring.

## Proof and skip reporting

- Capture the user action and the resulting state, not only the final screen.
- UI proof includes an ARIA snapshot and a screenshot of the resulting page.
- Mutation proof includes a second view of the stored value: another page, the mailbox, or a `$S/sql` query.
- Record the recipe ID (the file name without `.md`), entry point, result and artifact files in `run.md`, and each labelled step in `units.json`.
- Report an unreachable path with the attempted command and the unmet precondition. Never report a skipped entry point as verified through a different path.

## Feature entry contract

Each feature file is a recipe whose ID is its file name without `.md`. It opens with front matter in goodflows' `feature-file/1` format that lists the code it covers as `paths` globs from the repository root, then an H1 title and one paragraph describing the user-visible behaviour:

```markdown
---
paths:
  - "app/apps/goodbase_web/lib/goodbase_web/live/account_users_live.ex"
---
```

Point the globs at the code the recipe drives, and move them when that code moves; a glob that matches no file fails the catalog check. After the title the file uses exactly four H2 sections in this order.

1. `Sub-features` lists short IDs with one line for each behaviour.
2. `How to get to it (user POV)` lists every user entry point.
3. `Driving it with scripts/ui` starts with `Preconditions:`, each one a command that sets it up or checks it, and then bulleted steps with a bold name. A step gives the exact commands for the user action, then the exact command for every check and its expected output. A step whose result proves a unit outcome carries the unit's full ID and the outcome in parentheses, such as `(members.add: success)`, from the catalog that `mix goodbase.units` lists. A label the catalog doesn't declare fails the catalog check.
4. `Gotchas` lists traps that can waste or invalidate a verification run.

Write each check so that a reader who did not write the recipe runs it without working anything out:

- Give a command and what it prints. `prints` means the whole output, `contains` means the output includes the text, and `exits 1` means the command fails. `BASE_URL` in expected output stands for its value, such as `http://localhost:40089`. `ui text` prints what the page shows, so a badge styled in capitals prints `ADMIN`.
- A check that something is absent is a command too: an element is gone when `$S/ui count '<selector>'` prints `0`, and a text is gone when `$S/ui count 'text=<text>'` prints `0`. An empty state that the page renders as nothing, such as a list with no rows, is checked by counting the list's rows.
- Every value a command needs comes from an earlier command in the recipe, such as `MEMBERSHIP_ID` from `add-member` or an id from `ID=$($S/sql "select id from roles where name = 'Support'")`. Never leave a `<placeholder>` for the reader to fill.
- A step that needs another recipe names the steps to run, such as "Run the **Open the form** and **Submit** steps of [register](./register.md)", or uses a script from [People](#people).

Keep implementation details out of the map. Name only user paths, stable handles, required state, commands and observable proof.

## Product recipes

A product keeps its recipes in `app/apps/<app>/verify/`, in the same format, and never edits upstream's files here. Each product recipe ID starts with the app's name, with `-` for `_`, such as `shop-members` for the `shop` app, and differs from every upstream recipe ID. To change how a flow upstream covers is verified in the product, add a recipe such as `shop-members` and leave upstream's alone. The catalog check fails on a missing prefix or an upstream name and suggests one to use.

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
