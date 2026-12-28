# goodbase admin CLI

The command line for product owners: the superadmins and operators who run a product built on Goodbase. Use it to manage account policies and inbound webhooks for the whole installation, inspect the Runtime, and support individual accounts through the JSON API under `/api/v1`.

**Do not ship this CLI to your customers.** For a command line they can use, start from the [goodbase-cli template](https://github.com/agoodway/goodbase-cli). It has its own name, browser sign-in and no admin commands. See [Client templates](../../docs/clients/templates.md).

You can add commands for running your own product. Declare single-request commands in a table or add Rust handlers for multi-step workflows and local tools.

Built in Rust with a small dependency set. HTTPS uses Rustls, so no system OpenSSL is needed.

For local BEAM inspection, recording a LiveView save and comparing saved runs,
see [GoodBase Runtime](../../docs/runtime/README.md). Local commands work without an API key.
For audited production reads, follow the [operator guide](../../docs/runtime/production.md).

For local coding agents, `goodbase runtime mcp --worktree /absolute/checkout`
serves read-only tools over stdio. See [Runtime MCP](../../docs/runtime/README.md#connect-a-coding-agent-over-mcp)
for opt-in history and [workspace setup](../../docs/runtime/mcp-setup.md) for client configuration.

## Quick start

```sh
just cli release                      # from the repo root; binary at clients/cli/target/release/goodbase
cp clients/cli/target/release/goodbase /usr/local/bin/

# Superadmin commands: an admin key from /admin/api-keys
goodbase configure --env admin --url http://localhost:4000 --api-key sk_adm_xxxxxxxx
goodbase admin-profiles query --env admin --body '{"action":"list_operations"}'

# Work in an account as yourself: opens the browser
goodbase login --env me --url http://localhost:4000
goodbase me --env me --account acme-corp
```

Superadmin routes accept only an admin key, never a sign-in. Keep the two in separate environments as above, because an environment's sign-in is used before its key.

For software that runs without a person, store an API key instead: `goodbase configure --url <url> --api-key <key>`. Or use a service account's [OAuth client](#oauth-clients), which stores no secret. See [Credentials](#credentials).

## Commands

```sh
goodbase login                        # sign in through the browser
goodbase logout                       # revoke and remove the sign-in
goodbase configure                    # save the server URL and an API key (prompts)
goodbase me                           # who you are signed in as
goodbase service-accounts             # service accounts and their credentials
goodbase me --json                    # the API response, unchanged
goodbase account-settings --env admin --account acme-corp
goodbase openapi | jq '.paths | keys' # the OpenAPI document; needs no key
goodbase api GET /me                  # any endpoint, by method and path
goodbase api POST /widgets --body '{"name":"Example"}'
goodbase help [command]
```

Every command accepts `--env <name>`. Account-scoped commands and `api` accept `--account <slug>` to send `X-Goodbase-Account: <slug>` with a sign-in or a cross-account admin key (`configure`, `openapi`, and superadmin commands reject `--account`). Commands that send a credential also accept `--client-id`, `--client-secret` and `--client-scopes`. A failed request prints `Error: <status> <reason>` to stderr and exits 1.

### Users, feature flags and settings

These need an admin key and are refused for a `goodbase login` sign-in. Reading needs `api:read` and changing needs `api:write`.

```sh
goodbase users --search acme.com --env admin
goodbase users get alice@example.com --env admin
goodbase feature-flags override new_checkout on --for-account acme-corp --env admin
goodbase feature-flags delete old_checkout --confirm old_checkout --env admin
goodbase settings set debug_log:retention_days 14 --env admin
goodbase settings set example:api_token - --env admin < token.txt   # keeps a secret out of shell history
```

`goodbase help users`, `help feature-flags` and `help settings` list every subcommand. Superadmin rights and impersonation stay in the browser, at `/admin`: an API key can do neither.

## Credentials

| Credential | How to get it | Account |
|---|---|---|
| A person's sign-in | `goodbase login` | `--account`, or a default |
| Service account key (`sk_sa_`) | `/dashboard/accounts/<slug>/service-accounts`, or `goodbase service-accounts credential create` | Its own. No account header is sent, and `--account` is an error |
| Service account [OAuth client](#oauth-clients) | The same page, or `credential create` with `"kind":"oauth_client"` | Its own, as with a key |
| Admin key (`sk_adm_`, superadmins only) | `/admin/api-keys` | None, unless you pass `--account` |

The first one found is used:

1. `--client-id` and `--client-secret`. One of them is enough to choose this, and the other may come from its variable.
2. `GOODBASE_API_KEY`.
3. `GOODBASE_CLIENT_ID` and `GOODBASE_CLIENT_SECRET`.
4. The environment's sign-in.
5. The environment's stored key, saved with `configure --api-key`.

These are errors, and nothing is sent: an ID without a secret or the reverse, `--account` with a service account, `--client-scopes` while `GOODBASE_API_KEY` is the one used, and the client options on `configure`, `login`, `logout` or a public command.

A stored key or sign-in is sent only to the URL it was stored for. When `configure --url` or `login --url` changes an environment's URL, its stored key is removed unless you give a new one. When `GOODBASE_URL` names another server, the stored key is refused: set `GOODBASE_API_KEY` or the client variables too.

### Signing in

```sh
goodbase login --url https://app.example.com --account acme
goodbase login --env prod --url https://app.example.com --scopes api:read --account acme
goodbase logout --env prod
```

`login` opens the browser and receives the answer on a free port of `127.0.0.1`, so the browser must run on the same computer. `--no-browser` only prints the address. The server must use https, or http on this computer, and `--url` must be the address the server gives as its OAuth issuer: `http://127.0.0.1:4000` is refused when the server calls itself `http://localhost:4000`.

The CLI uses the server's shared local client when there is one. Otherwise it registers itself and keeps that client for later sign-ins to the same server, also after `logout`. Set `oauth_client_id` in `src/app_config.rs` to use a client of your own. Only the shared client may decide agent approvals.

Tokens are stored in the config file and sent only to the server that issued them. An expired one is renewed under a lock on `<config file>.lock`, so commands that run at once do not use the same refresh token twice. The lock file stays in place. Signing in again revokes the earlier sign-in and gives a new grant ID.

Production Runtime reads need a superadmin's sign-in with `--scopes api:read`, which a superadmin approves for one account at a time. Name the account with `--account`, even one the superadmin doesn't belong to. Without it, the reads use the account from `login`. See the [operator guide](../../docs/runtime/production.md).

### OAuth clients

```sh
export GOODBASE_URL=https://app.example.com
export GOODBASE_CLIENT_ID=... GOODBASE_CLIENT_SECRET=...
goodbase files
goodbase files --client-scopes api:read     # ask for less
```

The CLI trades the client ID and secret for an access token and uses that for its requests. Prefer the variable for the secret: other programs on the computer can read a command's options.

- **Scopes.** It asks for `api:read api:write`. If the client has only one of them, the server refuses: name it with `--client-scopes` or `GOODBASE_CLIENT_SCOPES`.
- **Server.** It must use https, or http on this computer, and its URL must be the one it gives as its OAuth issuer. The CLI does not follow redirects.
- **Cache.** Tokens are kept in `<config file>.tokens`, by default `~/.goodbase.json.tokens`, with the same protection as the config file. The client secret is never written. A token is reused only for the same server URL, client, secret and set of scopes, until 30 seconds before it expires, so a wrong secret fails at once. Commands that run at once share one token. The empty `<config file>.tokens*.lock` files are for that, one for the cache and one for each server, client and set of scopes. A damaged file is replaced. If the file cannot be written, commands still work, but each asks for its own token.
- **Refused tokens.** There is no refresh token. When the server answers 401 to a cached token, the CLI asks for a new one with the secret and sends the request once more.

See [Service accounts](../../docs/auth/service-accounts.md#oauth-clients) for creating, rotating and revoking a client.

### Service accounts

```sh
goodbase service-accounts create --body '{"name":"Export","purpose":"Nightly export"}'
goodbase service-accounts permissions <id> --body '{"permissions":["files:view"],"lock_version":1,"reason":"Reads files"}'
goodbase service-accounts credential create <id> --body '{"name":"CI","scopes":["api:read"],"expires_at":"2027-06-30T00:00:00Z"}'
goodbase service-accounts credential create <id> --body '{"kind":"oauth_client","name":"CI","scopes":["api:read"]}'
```

These need a person's sign-in. `credential create` prints the key, or the client ID and secret, once. `goodbase help service-accounts` has the rest.

## Configuration

Use `--config <path>` after the command to read and write a specific file. Otherwise the CLI checks `GOODBASE_CONFIG`, then `~/.goodbase.json` (under `%USERPROFILE%` on Windows), then `$XDG_CONFIG_HOME/goodbase/config.json` (under `~/.config` by default). The first save creates the legacy home file when no path is specified and neither file exists. Saves are private and atomic.

Set the top-level JSON field `"default_account": "acme"` to target an account by default. An explicit `--account` wins over `GOODBASE_ACCOUNT`, then the account chosen at `login`, then the file's `default_account`. User-scoped, public and superadmin commands ignore account defaults. Raw `api` requests send the account header only with an explicit `--account`.

Use `--timeout 10` to override `GOODBASE_TIMEOUT` (default 30 seconds). Requests that sign in or renew a token always get 30 seconds. Repeat `--header 'X-Trace: example'` to send multiple custom headers. These apply to every request made with the command’s client, except that sign-in and renewal requests leave out `Authorization`, `Content-Type`, `Content-Encoding` and `Idempotency-Key`. Use a separate client without those headers for third-party upload URLs.

```sh
goodbase configure --url https://app.example.com --api-key sk_sa_xxxxxxxx
goodbase configure --env dev --url http://localhost:4000 --api-key sk_sa_yyyyyyyy
goodbase configure show               # keys are masked, sign-in tokens never shown
goodbase me --env dev
```

The first environment you configure becomes the default.

Environment variables override the stored values:

| Value | Used first | Then |
|---|---|---|
| Server URL | `GOODBASE_URL` | the selected environment's URL |
| Credential | `GOODBASE_API_KEY`, then `GOODBASE_CLIENT_ID` with `GOODBASE_CLIENT_SECRET` | the selected environment's sign-in, then its key |

An empty variable counts as unset. A different `GOODBASE_URL` needs a credential variable as well, because stored credentials stay with their own URL. With both set, no config file is needed:

```sh
GOODBASE_URL=https://app.example.com GOODBASE_API_KEY="$API_KEY" goodbase me
```

A key or sign-in holds the scopes `api:read`, `api:write` or both, chosen when it is
created; `goodbase me` shows them. An endpoint also needs whatever permission
it names, from the user's roles in the account or
the service account's own permissions. `openapi.json` lists both for
each operation under `x-access`.

## Adding a command

Add commands here for the people who run your product. Commands for customers go in your copy of the [goodbase-cli template](https://github.com/agoodway/goodbase-cli).

When you add a route to the API that operators need:

1. Run `just cli spec-app` to export only product operations into `src/commands/app_openapi.json`.
2. Run `just cli test`. It fails and names each `superadmin: true` operation with no command. Other operations may have one, but do not need it: `goodbase api` reaches them.
3. Add a `Resource` to `src/commands/app.rs` and its help text to `help/<name>.txt`. The `example` module in `app.rs` is a worked, tested example to copy from.

An operation is one line:

```rust
op("list", Get, "/widgets").query(),          // widgets list --query 'limit=5'
op("get", Get, "/widgets/{id}").view(widget), // widgets get <id>
op("create", Post, "/widgets").body(),        // widgets create --body '{"name":"x"}'
```

- Each `{parameter}` in the path takes a positional argument, percent-encoded. An ID that starts with `-` goes after `--`: `widgets get -- -5`.
- `.query()` accepts `--query`; `.body()` requires `--body` and `.optional_body()` accepts it. A body is JSON, `@file` or `-` for standard input.
- `.public()` sends no credential.
- Without `.view(...)` the response prints as indented JSON. A view is a function in `app.rs` from the response to the text to print. `--json` always prints the response unchanged.

### Custom handlers

Use `.api_prefix("/api/v2")` to override the configured prefix for one operation. A handler receives the validated arguments and a context containing the operation, the built request and a client. It returns the exact bytes to print. Local commands need no credentials. For example, add this to `src/commands/app.rs` and include `LABELS` in a resource’s operations.

```rust
use super::{Args, CliError, CommandContext, CommandOutput, FlagKind, FlagSpec, Operation, kv};

const LABELS: Operation = op("labels", Get, "/labels")
    .public()
    .flags(&[FlagSpec {
        name: "--tag",
        kind: FlagKind::Value,
        required: true,
        repeatable: true,
        help: "A tag to include",
    }])
    .handler(labels);

fn labels(_: &CommandContext, args: &Args) -> Result<CommandOutput, CliError> {
    let tags = args.values("--tag").collect::<Vec<_>>().join(", ");
    Ok(kv(&[("Tags", &tags)]).into_bytes())
}
```

Add `.arguments(1)` to accept a positional argument that is not in the path, and read it with `args.positional(index)`, where 0 is the subcommand. When one command chooses between several API routes, list them with `.routes(&[(Put, "/widgets/{id}/on"), ...])`, so the coverage test counts them.

Read switches with `args.switch("--verbose")` and single values with `args.flag("--tag")`. Use the same flag kind across a resource’s operations. For views, import `text`, `list`, `table`, `format_bytes`, `yes_no` and `kv` from `super`.

For a workflow requiring a target account, call `crate::config::resolve(args)?` and use the connection’s `require_account()?` method. Call `ctx.client.execute(&ctx.request, args)` for the standard JSON exchange. When the operation declares a header such as `Idempotency-Key`, call `ctx.client.with_headers(&[(name, value)])?` first; the declared value replaces a `--header` of the same name. For other requests, `ctx.client.send(method, absolute_url, &auth, body, mode)` accepts the configured credential from `ctx.client.auth(&connection)?` (which renews an expired sign-in or OAuth client token, but does not retry a 401), or an explicit `AuthScheme::Bearer`, `ApiKey { header, value }` or `None`, and an optional `RequestBody::Json`, `Raw` or `Multipart`. JSON and byte modes return buffered bytes. `ResponseMode::Stream` returns a reader on success. Copy it to stdout and return an empty vector to avoid buffering a download. All transport types live in `crate::client`.

For typed SDK calls, use `ctx.sdk_client(args)?` or `ctx.account_client(args)?` with `crate::client::block_on(...)`. `account_client` sends no account header with a service account, and its `account_slug()` is then `None`. With an OAuth client, both replace a refused token and retry once, and print the reason to standard error when there is no new one. Both clients support `app_client` extension traits and reuse the CLI’s timeout, custom headers, zero-redirect policy, and secret redaction.

## Webhooks

`webhook-endpoints`, `webhook-deliveries`, `webhook-event-types`, `inbound-webhook-handlers`, `inbound-webhook-endpoints`, and `inbound-webhook-events` wrap the routes of the optional webhooks app (`app/apps/goodbase_webhooks`). They live in `src/commands/webhooks.rs`, which upstream maintains. The routes exist only on a server whose product mounts `webhook_api_routes()` or `inbound_webhook_api_routes()`; elsewhere these commands get a 404. Set `enable_webhooks: false` to omit them from your CLI.

## Agents

`agents` wraps `/api/v1/agents` from the standalone `goodbase-plugin-agent`. It lives in `src/commands/agent.rs`, which upstream maintains. Elsewhere these commands get a 404. Set `enable_agents: false` to omit them from your CLI.

- `agents list`, `conversations <agent>`, `start <agent>`, `show <conversation-id>`, `status <run-id>` and `cancel <run-id>` map one-to-one to the API.
- `agents ask <conversation-id> --text <text>` sends a message and polls the run until it finishes or waits for an approval, for at most `--wait` seconds (default 300). With `--new`, the argument is an agent name and a new conversation starts first. Each submission sends an `Idempotency-Key`, a new UUID unless you pass `--key`. The key is printed on standard error, and rerunning with the same `--key` and text replays the request instead of starting a second run.
- `agents approve <approval-id>` and `agents deny <approval-id>` require `goodbase login` through the server's shared local client, or a first-party SPA session. The server refuses API keys and other OAuth clients with 403, and the CLI then prints a link to decide in the browser at `/dashboard/accounts/<slug>/agents/...`.

`--json` prints the API response unchanged. For `ask` it prints the final run.

## Development

```sh
just cli check     # format check, lints and tests: the gate for any change
just cli run me    # run from source
just cli spec-app  # refresh only your product snapshot
just cli spec      # maintainers only, refresh shared crates/goodbase-client/openapi.json
```

Tests run the built binary against a one-request local server, with a temporary home directory, so they never touch your own config.

## Making it yours

You can give the admin CLI your product's name for your own team. Customize `src/app_config.rs` and install the release binary into Cargo’s bin directory with `just cli install widgets-admin`. The package name and lockfile stay unchanged.

```rust
use crate::config::AppConfig;

pub const APP: AppConfig = AppConfig {
    bin_name: "widgets-admin",
    product_name: "Widgets",
    env_prefix: "WIDGETS_ADMIN",
    config_filename: "widgets-admin.json",
    default_url: "https://widgets.example.com",
    hidden_resources: &["socket-token"],
    enable_webhooks: false,
    ..AppConfig::default()
};
```

Set `root_help` to a custom template with `{bin}`, `{product}`, `{PREFIX}`, `{setup}` and `{commands}` placeholders. Use `api_prefix` to change the default API path. A product resource with the same name as an upstream one replaces it. Keep product changes in `src/app_config.rs`, `src/commands/app.rs`, `src/commands/app_openapi.json` and your own help files.
