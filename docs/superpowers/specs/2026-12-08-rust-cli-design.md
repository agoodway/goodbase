# Starter Rust CLI for the API: design

## Intent

Goodbase is a base repo: people clone it to get a working app, API and plumbing. It should also hand them a working command-line client for that API. Bootstrap a Rust CLI in `clients/cli` that is a thin client over `/api/v1`, small enough to read in one sitting, and laid out so a cloner grows it into their own product's CLI as they add routes.

The model is the goodcases CLI (`~/Work/goodway/goodcases/cli`), especially its environment and credential handling. Read its `src/config.rs`, `src/args.rs`, `src/output.rs`, `src/main.rs`, `src/client.rs` (`send`, `execute`), `tests/config.rs` and the server helper at the top of `tests/api.rs` before planning. Carry the pattern over; do not carry over its product-specific machinery.

## Goals

- A `goodbase` binary built from `clients/cli` with the commands `configure`, `me`, `api`, `openapi` and `help`.
- Named environments with stored credentials, as goodcases does it, plus environment-variable overrides.
- A snapshot of the app's OpenAPI document in the crate, and a test that fails while the snapshot has an operation with no command.
- A clear, documented path for adding a command when a route is added.

## Non-goals

- Generated client code, typed response structs per schema, or an async runtime.
- OAuth or browser login. Auth is an API key only.
- Release packaging, install scripts, shell completions, or CI workflows.
- Table rendering, paging helpers, uploads and downloads. No route needs them yet; add them when one does.
- Any change to the Elixir apps.

## Anti-goals

- A key printed in full anywhere: output, errors, `configure show`, or logs.
- A config file readable by other users, or left truncated by a failed save.
- A CLI so abstract that a cloner cannot see how to add their first command.
- Upstream and user code sharing the same lines, so that every rebase on upstream conflicts.

## Constraints

- Rust edition 2024. Dependencies limited to `ureq` 3 (`default-features = false`, `rustls`), `serde`, `serde_json`, `rpassword`, and `tempfile`. No clap, no tokio.
- The API as it stands: `GET /api/v1/me` (bearer key), `GET /api/v1/openapi` (no key). Errors are `{"errors": {"detail": "..."}}`; a 422 from a changeset is `{"errors": {"<field>": ["..."]}}`.
- Keys are `pk_...` (read) and `sk_...` (read and write).
- The repo's ownership boundary (root `AGENTS.md`) applies: upstream maintains this crate, users extend it and rebase.
- `cargo fmt --check`, `cargo clippy --all-targets -- -D warnings` and `cargo test` pass.

## Approaches

1. **Goodcases pattern cut to starter size (picked).** A hand-written static command table drives option validation, request building and output. A spec snapshot and a coverage test say which command is missing. No generated code. Picked because it is readable, has a small dependency set, and is the pattern already proven in goodcases.
2. **Generated typed client (progenitor or similar) under hand-written commands.** Free request and response types, but an async stack, a build step, unreadable generated code, and every command still written by hand. Rejected: poor trade for a thin client.
3. **Commands derived from the spec at runtime.** New routes appear with no code, but output is generic JSON, help is weak, and a cloner has nothing to shape. Rejected.

## Design

### Decided with the user

- Option 1 above.
- Goodcases-style environments and credentials.
- Environment-variable overrides for the URL and the API key.

### Layout

```
clients/cli/
  Cargo.toml  Cargo.lock  .gitignore  justfile  README.md
  openapi.json            # spec snapshot
  help/                   # one .txt per command, plus root.txt
  src/
    main.rs               # dispatch
    args.rs               # hand-rolled parser, as goodcases
    config.rs             # environments, credentials, `configure`
    client.rs             # send / execute, error mapping
    request.rs            # builds a request from a table entry or raw `api` args
    format.rs             # human views and --json
    help.rs  output.rs
    commands.rs           # table types, lookup, and the merge of the two tables
    commands/base.rs      # upstream's resources (today: me, openapi)
    commands/app.rs       # the cloner's resources; ships empty
  tests/
    config.rs  api.rs  arguments.rs  help.rs
```

### Commands

- `goodbase configure [--env <name>] [--url <url>] [--api-key <key>]` and `goodbase configure show [--env <name>]`: as goodcases. Without `--url` and `--api-key` it prompts for both, reading the key without echo at a terminal.
- `goodbase me [--json]`: `GET /api/v1/me`. The human view lists user email, account name and slug, key name, type and expiry, owner yes/no, and permissions.
- `goodbase api <method> <path> [--body <json|@file|->] [--query <query>]`: any endpoint, body printed unchanged. Path is relative to `/api/v1`; a leading `/api/v1` is ignored.
- `goodbase openapi`: prints the served spec. Needs a base URL but no key.
- `goodbase help [command]`, `--help`, `-h`, `--version`.
- Every command accepts `--env <name>`.

### Credentials

Config file `~/.goodbase.json` (`%USERPROFILE%` on Windows), same shape as goodcases: `default_env` and `environments: [{name, base_url, api_key}]`. Saved atomically through a same-directory temp file, mode 0600 on Unix. The first environment configured becomes the default. `configure show` masks keys to first four and last four characters. A malformed file is reported and never overwritten.

Resolution order for a request, highest first:

| Value | 1 | 2 | 3 |
|---|---|---|---|
| Base URL | `GOODBASE_URL` | the selected environment's `base_url` | none: error naming `configure` |
| API key | `GOODBASE_API_KEY` | the selected environment's `api_key` | none: error naming `configure` |

The selected environment is `--env <name>`, else `default_env`. An empty variable counts as unset. With both variables set, no config file is needed. Naming an `--env` that does not exist is an error even when both variables are set. `configure` never writes values taken from the variables into the file.

### Errors and output

- Exit 0 on success; 1 on bad arguments, missing configuration, transport failure or a non-2xx response.
- A failed request prints `Error: <status> <detail>` to stderr, using `errors.detail` when present, the field errors for a 422, and the status alone otherwise. The key never appears.
- `--json` prints the response body unchanged on any table command.

### Spec snapshot

- `just spec` writes `openapi.json` from the app with `mix openapi.spec.json --spec GoodBaseWeb.ApiSpec`, with `PORT` and `PHX_HOST` pinned so a worktree's port does not change the file. `just spec-url [url]` fetches it from a running server instead.
- A test reads the snapshot and fails for any operation that neither table covers. The spec route and the docs route are not in the spec, so they need no exemption.

### Calls made by the designer (not decided with the user; correct if wrong)

- **Two command tables.** Upstream's commands live in `commands/base.rs` and `help/`; the cloner's go in `commands/app.rs`, which upstream ships empty and never edits again. This is the CLI's version of the repo's ownership boundary, so a rebase on upstream does not conflict with a cloner's commands. `help.rs` needs the same split, or a lookup that needs no per-command edit in an upstream file.
- **One-place rename.** The binary name, the config file name and the variable prefix all come from the package name in `Cargo.toml` (`goodbase` → `~/.goodbase.json`, `GOODBASE_`; a hyphen becomes an underscore in the prefix). Help text uses a placeholder for the name, filled in when printed. A cloner renames the CLI by changing `name` in `Cargo.toml`, plus at most one test helper where Cargo needs the literal.
- **Default URL** offered by `configure`: `http://localhost:4000`, the app's default dev port.
- **`configure show` reports active overrides**: when `GOODBASE_URL` or `GOODBASE_API_KEY` is set, it says so (key masked) beneath the stored environments.
- **No `GOODBASE_ENV`.** Only the two variables asked for.
- **Just recipes.** `clients/cli/justfile` has `build`, `release`, `test`, `check`, `run`, `spec` and `spec-url`. The root `justfile` reaches them as `just cli <recipe>`.
- **Docs.** `clients/cli/README.md` covers quick start, commands, configuration and "adding a command". Root `AGENTS.md` gains a short section: what `clients/cli` is, the two-table boundary, and that `just cli check` is its gate.
- **Tests** follow goodcases: the binary run as a subprocess with a temp `HOME`, against a one-connection local TCP server. Coverage: config (save, mask, mode 0600, malformed file kept, URL trailing slashes trimmed, prompts), override precedence for each variable, `me` human and `--json` output, 401/403/422 error text, `api` and `openapi`, argument errors, and help for every command.

- **Operation shapes the table supports from day one.** Any method (`GET`, `POST`, `PUT`, `PATCH`, `DELETE`), path parameters filled from positional IDs (percent-encoded), an optional raw `--query`, and an optional raw `--body` (`<json>`, `@file` or `-`). Nothing finer: no per-field options, no typed query fields. This is so a cloner's first write route needs no edit to an upstream file. No shipped command uses IDs or bodies, so request building for them is covered by unit tests in `request.rs`, and `api` exercises bodies and queries end to end.
- **Output of a command with no view.** Pretty-printed JSON. A table entry may carry an optional view function; `me`'s lives in `format.rs`, a cloner's lives in `commands/app.rs`. `--json` always prints the body unchanged. `format.rs` exposes no helper interface yet.
- **The snapshot is a generated file with one owner at a time.** `openapi.json` is upstream's until a cloner adds a route, then theirs. If a rebase conflicts on it, the cloner takes either side and reruns `just spec`. `just spec` takes the spec module as a parameter, defaulting to `GoodBaseWeb.ApiSpec`, in case a cloner's routes are described by another module. (Approved by the user.)

### Out of scope, agreed with the user

- The app has no extension point for a user app's API routes: `GoodBaseWeb.ApiSpec` reads `GoodBaseWeb.Router` only, and that router invites edits in place. That is an upstream gap in the Elixir apps and out of scope here. The CLI assumes the served spec at `/api/v1/openapi` is the whole API, whichever module builds it.

### Left to the builder

- The internal shape of the table types, so long as adding a `GET` route is a few lines in `commands/app.rs` plus a help file.
- How the two help sources are joined.
- Whether `mix openapi.spec.json` must run from `app/` or `app/apps/goodbase_web`, and the exact pinned values.
- How the root `justfile` exposes the CLI recipes (a module or forwarding recipe), given it sets its working directory to `app`.
- The final step: build the binary and run `configure`, `me`, `openapi` and `api GET /me` against a running dev app with a real key (see `.claude/skills/verify-goodbase/features/api.md` for making one), including one run using only the two variables.
