---
name: verify-goodbase
description: Launch Goodbase (the Phoenix umbrella in app/) on a disposable database and drive it to prove a feature works, with evidence saved under .verify/goodbase/. Covers the web UI in a real browser, the JSON API, and the OAuth server and MCP endpoint over HTTP. Use to verify a change in the running app, reproduce a bug, or capture proof for a review, when passing tests are not enough.
---

# Verify Goodbase

Goodbase has three surfaces: a server-rendered Phoenix LiveView web UI, a JSON API at `/api/v1`, and an OAuth server with an MCP endpoint for each account. The CLI in `clients/cli` is tested on its own and is not driven here. A run launches its own instance, drives the features in [`features/`](features/README.md) through a headless Chromium and `curl`, writes evidence, and tears the instance down.

All commands run from the repo root. `S` is this skill's `scripts/` directory:

```bash
S=.claude/skills/verify-goodbase/scripts
```

## Launch

```bash
$S/launch
```

`launch` creates everything the run owns, then prints `RUN_DIR` and `BASE_URL`:

- A new database `goodbase_verify_<time>_<pid>`, built from nothing by the repo's own `mix setup` (create, migrate, seed, build assets) with `DATABASE_URL` pointing at it. The dev database `goodbase_dev` is never touched, and neither is a worktree's own `BRANCH_DB` database.
- `mix phx.server` in `MIX_ENV=dev` on a free port. Dev is the verification target: it has the local mailbox at `/dev/mailbox`, and it recompiles on each request, so the running code is always the checkout.
- A headless Chromium with one tab, which `$S/ui` drives.

Ready means `launch: ready` was printed: the log-in page and both asset bundles answered 200 and the browser accepts commands. First launch after a dependency change takes minutes; later ones about 15 seconds. On failure `launch` names the log to read (`setup.log`, `server.log` or `browser.log` in the run folder); run `$S/cleanup` before trying again.

Prerequisites, which `launch` does not install: Postgres 15 or newer on `localhost:5432` with user `postgres` / password `postgres`, Elixir and the fetched deps, `node`, the `playwright` npm module (found through the `playwright` binary on `PATH`, or `PLAYWRIGHT_MODULES=<a node_modules dir>`), and a Chromium (Playwright's, or `chromium` / `google-chrome` on `PATH`, or `VERIFY_CHROMIUM=<binary>`).

Runs are isolated, so several can run side by side and next to the developer's own `mix phx.server`. Every other script acts on the default run, which is the last plain `launch`. So `launch` refuses to start while that run is still live, and names it. To run beside it, start with `VERIFY_KEEP_CURRENT=1 $S/launch` and then `export VERIFY_RUN_DIR=<the RUN_DIR it printed>` for every later command, `cleanup` included. Without that variable, `ui`, `doctor` and `cleanup` act on the other run.

Seed data in every fresh instance:

- User `user@example.com`, password `password1234password1234`, confirmed, superadmin.
- Accounts `Acme Corp` (the user is owner) and `Globex Industries` (owner).

## Doctor

```bash
$S/doctor
```

Read-only. Run it after launch and whenever something looks off. It checks that the server process is alive, the port is held by that process, the log-in page and assets answer, the seed user exists as a superadmin in this run's database, no migration is pending, and the browser answers. It prints the commit and the count of changed paths. Exit 0 and `doctor: healthy` mean the instance is worth driving. Anything else: read the `FAIL` lines, then `$S/cleanup` and launch again. Never drive an instance that `launch` did not start in this run.

## Drive

`$S/ui <command>` performs one action in the run's browser tab. Cookies and page state persist between calls, so a journey is a sequence of calls. `$S/ui help` lists every command:

```bash
$S/ui goto /users/log-in                 # prints status, final URL, title
$S/ui fill '#login_form_password input[name="user[email]"]' user@example.com
$S/ui click 'role=button[name="Log in only this time"]'
$S/ui text '#dashboard-account-name'     # also: attr, count, url
$S/ui wait '#debug-log-entries tr'       # also: gone
$S/ui select '#debug-log-filters select >> nth=0' error
$S/ui post /users/log-in 'user[foo]=bar' # form POST as the signed-in browser
$S/ui accept '#delete-role-<role id>'    # click, and accept the confirm dialog
$S/ui snapshot log-in/01-form.aria.txt   # ARIA tree + URL, into the run folder
$S/ui screenshot log-in/01-form.png
$S/ui reset                              # clear cookies: signed out
```

- Selectors are Playwright selectors. Prefer the app's DOM ids (`#debug-log-filters`) and roles with accessible names (`role=link[name="Log out"]`). A selector that matches several elements is an error; narrow it, or append `>> nth=0`.
- `goto`, `click` and `press` return once navigation has finished and LiveView is connected and idle. No sleeps are needed.
- A failed command exits 1 with one line on stderr. That is a finding: snapshot the page and read it before retrying.
- To learn a page you have no recipe for, `snapshot` it and read the file.
- Sign in as the seed user with the three log-in lines above (recipe and variants in [`features/log-in.md`](features/log-in.md)). Start each feature from `$S/ui reset`.
- A `click` on a control that opens a browser confirm dialog dismisses the dialog, so nothing happens. Use `accept` there. `accept` fails when no dialog opens.
- The JSON API, the OAuth endpoints and the MCP endpoint are driven with `curl` against `BASE_URL` (from `<run folder>/instance.env`). Only the OAuth consent step needs the browser. `$S/callback <port> [count] &` stands in for an OAuth client's loopback redirect address, so the browser lands on a real page and `$S/ui url` prints the address with its `code` or `error`.
- Email (magic links, confirmations) is read at `/dev/mailbox`, which lists what this instance sent.
- Side effects are checked in this run's database: `PGPASSWORD=postgres psql -h localhost -U postgres -Atc "<sql>" "$DB"`, with `DB` from `<run folder>/instance.env`. Read only; never write to it to set up or fake a state.

The recipes, entry points and expected end states for each feature are in [`features/`](features/README.md). Read its README, then the file for the feature you are proving. Drive every entry point the feature file lists that your change could affect; a proof through one convenient entry point is incomplete.

## Evidence

Every run writes to `.verify/goodbase/<run-id>/` at the repo root (`RUN_DIR`, created by `launch`). `<run-id>` is the UTC launch time and the short commit SHA, such as `20261207T193737Z-a1b2c3d` (`nocommit` in a repo without commits). `launch` adds `.verify/` to the root `.gitignore`, so evidence is never committed.

Per feature, save under `<feature-id>/` with numbered names (`01-form.png`, `02-signed-in.aria.txt`):

- A screenshot and an ARIA snapshot of the state before the action and of the state after it.
- The output of the `ui` commands that assert something (`text`, `count`, `goto` status), redirected to a `.txt` file.
- For a side effect, the `psql` query and its output.
- For an HTTP call, the status and body, with access tokens, refresh tokens, authorization codes and API keys cut out.

`launch` already keeps `server.log`, `setup.log`, `browser.log` and `instance.env` there.

Proof standards:

- Drive the real user path in the browser. Never reach state through `mix run`, IEx, SQL writes, or a test-only route.
- Capture the action and the resulting state, not only the final screen.
- Verify side effects (rows, emails in `/dev/mailbox`) next to what is visible.
- A feature whose precondition is missing is `failed`, with the reason. Never weaken a journey to make it pass, and never report an entry point as verified through a different one.

Finish by writing `<run folder>/run.md`. It opens with this YAML front matter, then a free Markdown index (one section per feature: what was driven, what was seen, which files prove it):

```yaml
---
format: "gs-verify-run-notes/1"
set:
  path: "[path of the scenario set file from the repository root]"
  sha256: "[64 lowercase hex characters]"
commit: "[full SHA the app was built from]"
branch: "[branch, or null without the quotes]"
dirty: false
changed_files: []
started_at: "[UTC time the run started, such as 2026-11-19T14:30:00Z]"
finished_at: "[UTC time the run finished]"
results:
  - id: 1
    result: failed
    failed_step: "3"
    reason: "[what failed, or why it did not run, or null without the quotes]"
    evidence:
      - "03-cancel.png"
features:
  - id: "[feature ID]"
    entry_point: "[entry point]"
    result: passed
drift: []
---
```

- The file starts with a line that holds only `---`, and the front matter ends at the next such line.
- `format` is `"gs-verify-run-notes/1"`. Quote every string with double quotes. Numbers, `true`, `false`, `null`, and the result values stay bare.
- `set` names the scenario set the run drove, when it came from a file: its `path` from the repository root, and `sha256`, the lowercase SHA-256 of the copy saved as `scenarios.md` in the run folder. Leave `set` out when the run drove no set from a file.
- `commit` is the full SHA the app was built from (`git rev-parse HEAD`); in a repo without commits write `"none"`. `dirty` is `true` when `git status --porcelain` printed anything, and `changed_files` then lists those paths. Otherwise `dirty` is `false` and `changed_files` is `[]`.
- `started_at` (`STARTED_AT` in `instance.env`) and `finished_at` are UTC times in RFC 3339.
- `results` has exactly one entry per scenario id in `scenarios.md`, or is `[]` when the run drove no scenario set. `id` is the scenario's integer id. `result` is `passed`, `failed`, or `not_run`. `failed_step` is the step number as a quoted string, such as `"3"`, or `null`. `reason` says what failed or why the scenario did not run, or is `null` for a passed one. `evidence` lists the proving files, as paths relative to the run folder.
- `features` lists each feature driven, with its feature ID (the file name in `features/` without `.md`), entry point, and `passed` or `failed`, or is `[]`. `drift` lists each place the feature map no longer matched the app, as a string, or is `[]`.

## Cleanup

```bash
$S/cleanup
```

Run it at the end of every run, and after every failed launch or abandoned attempt. It stops the server and browser that `launch` started (by their recorded process groups, never by name), drops this run's `goodbase_verify_*` database, and removes the browser's scratch profile. It keeps the run folder and never removes `.verify/`. It is safe to run twice. Afterwards, confirm `run.md` and the artifacts are still in the run folder.

## Helpers

All in `scripts/`, all executable, all locating the repo themselves:

- `launch`: start a disposable instance. No arguments. `VERIFY_KEEP_CURRENT=1` starts it beside a live run.
- `doctor`: read-only health check of that instance. No arguments.
- `ui <command> [args]`: one browser action. `ui help` for the list.
- `callback <port> [count]`: answer `count` requests (default 1) on `127.0.0.1:<port>` and print each request target. It exits after the last one, or after 300 seconds.
- `cleanup`: tear the instance down, keep the evidence. No arguments.
- `lib.sh`: shared by `launch`, `doctor` and `cleanup`; not run directly.

## Known limits

- Email is only ever delivered to the local mailbox; real delivery is not verifiable here.
- Dev renders Phoenix's debug error page for 404 and 500. Assert the status that `ui goto` prints, not the page's look.
- The instance recompiles the checkout on each request. When the checkout changes during a run, for example a new migration from another session, pages start answering 503 with `PendingMigrationError` and `doctor` fails. Clean up and launch again.
