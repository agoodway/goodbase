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
- `catalog.json` in the run folder: the feature catalog from `mix goodbase.units --json`, with each unit, its outcomes, and the recipes that label a step with each outcome (`recipes` on the outcome; `no_browser_step` lists the rest).
- `mix phx.server` in `MIX_ENV=dev` on a free port. Dev is the verification target: it has the local mailbox at `/dev/mailbox`, and it recompiles on each request, so the running code is always the checkout.
- Two headless Chromiums, each with one tab and its own cookies. `$S/ui` drives the first, and the second when `VERIFY_BROWSER=2` is set, so two people can be signed in at once. Neither loads Tidewave's dev toolbar, which would cover the dashboard's account switcher.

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
$S/ui check '#permission-members-view'   # also: uncheck; both wait for LiveView
$S/ui focus '#some-button'; $S/ui press Enter   # for a control a fixed element covers
$S/ui accept '#some-button'              # click, and accept a browser confirm dialog
$S/ui snapshot log-in/01-form.aria.txt   # ARIA tree + URL, into the run folder
$S/ui screenshot log-in/01-form.png
$S/ui reset                              # clear cookies: signed out
```

- Selectors are Playwright selectors. Prefer the app's DOM ids (`#debug-log-filters`) and roles with accessible names (`role=link[name="Log out"]`). A selector that matches several elements is an error; narrow it, or append `>> nth=0`.
- `goto`, `click` and `press` return once navigation has finished and LiveView is connected and idle. No sleeps are needed.
- A failed command exits 1 with one line on stderr. That is a finding: snapshot the page and read it before retrying.
- To learn a page you have no recipe for, `snapshot` it and read the file.
- Sign in as anyone with `$S/sign-in <email>`, which follows an emailed log-in link; the seed user's password form is in [`features/log-in.md`](features/log-in.md). Start each feature from `$S/ui reset`.
- A second person comes from `eval "$($S/add-member <email> <account slug> <role name>)"`, which registers them and adds them on the Add user form through the browser, then signs out. [`features/README.md`](features/README.md#people) has the details.
- A `click` on a control that opens a browser confirm dialog dismisses the dialog, so nothing happens. Use `accept` there. `accept` fails when no dialog opens.
- The JSON API, the OAuth endpoints and the MCP endpoint are driven with `curl` against `BASE_URL` (from `<run folder>/instance.env`). Only the OAuth consent step needs the browser. `$S/callback <port> [count] &` stands in for an OAuth client's loopback redirect address, so the browser lands on a real page and `$S/ui url` prints the address with its `code` or `error`.
- Email is read with `$S/mail <address> [subject]` and links in it with `$S/mail-link <address>`; `/dev/mailbox` lists what this instance sent.
- Side effects are checked in this run's database with `$S/sql "<query>"`, which runs read-only. Never write to the database to set up or fake a state.

The recipes, entry points and expected end states for each feature are in [`features/`](features/README.md), and a product's own recipes in `app/apps/<app>/verify/`. Read the README, then the recipe for the feature you are proving. Drive every entry point the recipe lists that your change could affect; a proof through one convenient entry point is incomplete.

A recipe step that proves a unit outcome carries its label, such as `(members.add: success)`. When your change touches a unit, find its outcomes in `catalog.json` and drive the steps labelled with them. An outcome with no labelled step has no browser proof yet; write a step for it when the browser is the place to prove it.

## Evidence

Every run writes to `.verify/goodbase/<run-id>/` at the repo root (`RUN_DIR`, created by `launch`). `<run-id>` is the UTC launch time and the short commit SHA, such as `20261207T193737Z-a1b2c3d` (`nocommit` in a repo without commits). `launch` adds `.verify/` to the root `.gitignore`, so evidence is never committed.

Per recipe, save under `<recipe-id>/` with numbered names (`01-form.png`, `02-signed-in.aria.txt`):

- A screenshot and an ARIA snapshot of the state before the action and of the state after it.
- The output of the `ui` commands that assert something (`text`, `count`, `goto` status), redirected to a `.txt` file.
- For a side effect, the `sql` query and its output.
- For an HTTP call, the status and body, with access tokens, refresh tokens, authorization codes and API keys cut out.

`launch` already keeps `server.log`, `setup.log`, `browser.log` and `instance.env` there.

Proof standards:

- Drive the real user path in the browser. Never reach state through `mix run`, IEx, SQL writes, or a test-only route.
- Capture the action and the resulting state, not only the final screen.
- Verify side effects (rows, emails in `/dev/mailbox`) next to what is visible.
- A feature whose precondition is missing is `failed`, with the reason. Never weaken a journey to make it pass, and never report an entry point as verified through a different one.

Finish by writing two files to the run folder: `run.md`, which says what the run proved, and `units.json`, which says which unit outcomes it proved. Write both for every run, whether or not it followed a scenario set.

When the run follows a scenario set (a `qa-scenarios/2` file, such as one goodflows stores for a change request), copy the file byte for byte to `scenarios.md` in the run folder with `cp` before you drive anything, and never edit the copy.

`run.md` opens with this YAML front matter, goodflows' `verify-run-notes/1` format, then a free Markdown index (one section per scenario or recipe: what was driven, what was seen, which files prove it):

```yaml
---
format: "verify-run-notes/1"
set:
  path: "[path of the scenario set file from the repository root]"
  sha256: "[SHA-256 of scenarios.md in this run folder]"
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
      - "account-users/03-cancel.png"
features:
  - id: "account-users"
    entry_point: "[entry point]"
    result: passed
drift: []
---
```

- The file starts with a line that holds only `---`, and the front matter ends at the next such line.
- Quote every string with double quotes. Numbers, `true`, `false`, `null`, and the result values stay bare. No YAML anchors or aliases.
- `set` names the scenario set the run followed: its `path` from the repository root, and `sha256`, the lowercase SHA-256 of `scenarios.md` (`sha256sum scenarios.md`). Leave `set` out when the run followed no set.
- `commit` is the full SHA the app was built from (`git rev-parse HEAD`). `dirty` is `true` when `git status --porcelain` printed anything, and `changed_files` then lists those paths. Otherwise `dirty` is `false` and `changed_files` is `[]`.
- `started_at` (`STARTED_AT` in `instance.env`) and `finished_at` are UTC times in RFC 3339.
- `results` has exactly one entry per scenario in `scenarios.md`, by its id, or is `[]` when the run followed no set. `result` is `passed`, `failed`, or `not_run`. `failed_step` is the step number as a quoted string, such as `"3"`, or `null`. `reason` says what failed or why the scenario did not run, or is `null` for a passed one. `evidence` lists the proving files, as paths relative to the run folder; each holds at least one byte.
- `features` has one entry per recipe driven, even one driven through several entry points: its recipe ID (its file name without `.md`, such as `account-users` or `shop-members`), `entry_point` naming the entry points driven, and `passed`, or `failed` when any of its drives failed. It is `[]` when the run drove no recipe. Unit names never go here; they go in `units.json`. `drift` lists each place a recipe no longer matched the app, as a string, or is `[]`.

`units.json` has one entry per labelled step in the recipes the run drove, one for each label when a step has two:

```json
{
  "commit": "[the same full SHA as run.md]",
  "steps": [
    {"recipe": "account-users", "step": "Add", "unit": "members.add", "outcome": "success",
     "entry_point": "/dashboard/accounts/acme-corp/users", "result": "passed", "reason": null,
     "evidence": ["account-users/03-added.png"]}
  ]
}
```

- `step` is the step's bold name in the recipe, and `unit` and `outcome` its label. `result` is `passed`, `failed`, or `not_run`, for a labelled step of a driven recipe that the run skipped. `reason` says what failed or why the step did not run, or is `null` for a passed one.
- `steps` is `[]` when no recipe driven has a labelled step.

With goodflows installed, `goodflows cr validate <run folder>` checks a run that followed a set, and `goodflows cr runs upload <run folder>` stores it with its change request. Goodbase needs neither, and a run without a set stays local.

## Cleanup

```bash
$S/cleanup
```

Run it at the end of every run, and after every failed launch or abandoned attempt. It stops the server and browser that `launch` started (by their recorded process groups, never by name), drops this run's `goodbase_verify_*` database, and removes the browser's scratch profile. It keeps the run folder and never removes `.verify/`. It is safe to run twice. Afterwards, confirm `run.md`, `units.json` and the artifacts are still in the run folder.

## Helpers

All in `scripts/`, all executable, all locating the repo themselves:

- `launch`: start a disposable instance. No arguments. `VERIFY_KEEP_CURRENT=1` starts it beside a live run.
- `doctor`: read-only health check of that instance. No arguments.
- `ui <command> [args]`: one browser action. `ui help` for the list. `VERIFY_BROWSER=2` runs it in the second browser.
- `sign-in <email>`: sign the browser in as `email` with an emailed link, confirming the address when needed.
- `add-member <email> <account slug> <role name>`: register `email` and add them to the account with that one role, through the pages, then sign out. Prints `MEMBERSHIP_ID=` and `USER_ID=` lines for `eval`.
- `mail <address> [subject]`: print the newest email to `address`, waiting up to 10 seconds when a subject is given.
- `sql "<query>"`: run a read-only query on the run's database.
- `mail-link <address>`: print the sign-in or confirmation link from the newest email to `address`. The mailbox page shows the body in a frame that `ui` can't read.
- `callback <port> [count]`: answer `count` requests (default 1) on `127.0.0.1:<port>` and print each request target. It exits after the last one, or after 300 seconds.
- `cleanup`: tear the instance down, keep the evidence. No arguments.
- `lib.sh`: shared by `launch`, `doctor` and `cleanup`; not run directly.

## Known limits

- Email is only ever delivered to the local mailbox; real delivery is not verifiable here.
- Dev renders Phoenix's debug error page for 404 and 500. Assert the status that `ui goto` prints, not the page's look.
- The instance recompiles the checkout on each request. When the checkout changes during a run, for example a new migration from another session, pages start answering 503 with `PendingMigrationError` and `doctor` fails. Clean up and launch again.
