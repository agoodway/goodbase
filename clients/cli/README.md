# goodbase CLI

The starter command-line client for the app's JSON API under `/api/v1`. It is a thin client: each command is one API operation, declared in a table you can read in one sitting and extend as you add routes.

Built in Rust with a small dependency set. HTTPS uses Rustls, so no system OpenSSL is needed.

## Quick start

```sh
just cli release                      # from the repo root; binary at clients/cli/target/release/goodbase
cp clients/cli/target/release/goodbase /usr/local/bin/

goodbase configure --url http://localhost:4000 --api-key sk_your_api_key
goodbase me
```

Create an API key in the app at `/dashboard/accounts/<account>/api-keys`.

## Commands

```sh
goodbase configure                    # save the server URL and API key (prompts)
goodbase me                           # who the key acts as
goodbase me --json                    # the API response, unchanged
goodbase openapi | jq '.paths | keys' # the OpenAPI document; needs no key
goodbase api GET /me                  # any endpoint, by method and path
goodbase api POST /widgets --body '{"name":"Example"}'
goodbase help [command]
```

Every command accepts `--env <name>`. A failed request prints `Error: <status> <reason>` to stderr and exits 1.

## Configuration

Config is stored at `~/.goodbase.json` (Windows: `%USERPROFILE%\.goodbase.json`), readable only by you, and replaced atomically on save.

```sh
goodbase configure --url https://app.example.com --api-key sk_xxxxxxxx
goodbase configure --env dev --url http://localhost:4000 --api-key sk_yyyyyyyy
goodbase configure show               # keys are masked
goodbase me --env dev
```

The first environment you configure becomes the default.

Two environment variables override the stored values:

| Value | Used first | Then |
|---|---|---|
| Server URL | `GOODBASE_URL` | the selected environment's URL |
| API key | `GOODBASE_API_KEY` | the selected environment's key |

Each variable overrides its own value only, and an empty one counts as unset. With both set, no config file is needed:

```sh
GOODBASE_URL=https://app.example.com GOODBASE_API_KEY="$API_KEY" goodbase me
```

A key holds the scopes `api:read`, `api:write` or both, chosen when it is
created; `goodbase me` shows them. An endpoint also needs whatever permission
it names, from the user's roles in the account. `openapi.json` lists both for
each operation under `x-access`.

## Adding a command

When you add a route to the API:

1. Run `just cli spec`. It rewrites `openapi.json`, the snapshot of the API's OpenAPI document.
2. Run `just cli test`. `every_operation_in_the_snapshot_has_a_command` fails and names the operation with no command.
3. Add a `Resource` to `src/commands/app.rs` and its help text to `help/<name>.txt`. The `example` module in `app.rs` is a worked, tested example to copy from.

An operation is one line:

```rust
op("list", Get, "/widgets").query(),          // widgets list --query 'limit=5'
op("get", Get, "/widgets/{id}").view(widget), // widgets get <id>
op("create", Post, "/widgets").body(),        // widgets create --body '{"name":"x"}'
```

- Each `{parameter}` in the path takes a positional argument, percent-encoded. An ID that starts with `-` goes after `--`: `widgets get -- -5`.
- `.query()` accepts `--query`; `.body()` requires `--body` and `.optional_body()` accepts it. A body is JSON, `@file` or `-` for standard input.
- `.public()` sends no API key.
- Without `.view(...)` the response prints as indented JSON. A view is a function in `app.rs` from the response to the text to print. `--json` always prints the response unchanged.

## Webhooks

`webhook-endpoints`, `webhook-deliveries`, `webhook-event-types`, `inbound-webhook-handlers`, `inbound-webhook-endpoints`, and `inbound-webhook-events` wrap the routes of the optional webhooks app (`app/apps/goodbase_webhooks`). They live in `src/commands/webhooks.rs`, which upstream maintains. The routes exist only on a server whose product mounts `webhook_api_routes()` or `inbound_webhook_api_routes()`; elsewhere these commands get a 404. Once you mount them, `just cli spec` adds them to `openapi.json` and the commands already cover them.

## Development

```sh
just cli check     # format check, lints and tests: the gate for any change
just cli run me    # run from source
just cli spec      # refresh openapi.json from the app
just cli spec-url  # the same, from a running server
```

Tests run the built binary against a one-request local server, with a temporary home directory, so they never touch your own config.

## Making it yours

- **Rename it.** Change `name` in `Cargo.toml`. The binary, the config file (`~/.<name>.json`) and the variable prefix (`<NAME>_URL`, `<NAME>_API_KEY`) follow. Then change the one literal Cargo requires, `CARGO_BIN_EXE_goodbase` in `tests/common/mod.rs`. The tests take every other name from the package.
- **Rebase on upstream.** `src/commands/app.rs` is yours and upstream never edits it. Upstream's commands are in `src/commands/base.rs`. If `openapi.json` conflicts, take either side and run `just cli spec`.
