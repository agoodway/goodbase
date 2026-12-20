# Set up MCP clients in a Goodbase checkout

Run these commands from a trusted Git checkout with Python 3.11 or newer,
Bash and just. Setup writes only the selected local settings. It does not
launch the app, execute the supplied binary, connect to a server, grant tool
approvals or set Runtime capture flags.

## Tidewave

**Tidewave can run Elixir and SQL with the dev app's privileges.** Use a
disposable development database and check which process owns the port before
connecting a client. Keep tool approvals enabled.

```bash
just port
just mcp --codex --amp --tidewave --dry-run
just mcp --codex --amp --tidewave
```

Select clients with `--codex`, `--amp`, `--grok`, `--claude` or `--antigravity`.
Combine flags or use `--all` for all five. Choose `--tidewave`, `--runtime PATH`
or both. Selecting a client alone never enables Tidewave.

Workie runs the setup hook after assigning a port. Amp orb setup uses the
same opt-in. Both skip configuration unless you supply a comma-separated
list of client names, for example
`GOODBASE_TIDEWAVE_CLIENTS=codex,amp workie begin feat/my-change`.
These hooks only configure Tidewave. For an existing checkout, run
`just mcp --amp --tidewave` or choose your preferred clients.

The URL is `http://127.0.0.1:PORT/tidewave/mcp`. As with `just port`, the
launch shell's `PORT` wins, followed by the first literal port found in
`app/.env.dev.local`, `app/.env.dev`, `app/.env.local`, `app/.env`, then
4000. Use the same shell settings for setup and `just up`. Setup never
sources env files. Use a numeric port without substitutions.

Setup refuses a port shared with another Git worktree's dev settings or a
matching URL in its local client files. Assign a unique `PORT` in
`app/.env.dev.local` and check for a shell override if that happens.
This check cannot establish the identity of a running server or detect
independent clones and unsaved launch overrides.

## Runtime only

Use a trusted Linux CLI build with `runtime-local` and the `runtime mcp`
subcommand. Verify the build supports that subcommand before configuring it.

```bash
gb="$PWD/clients/cli/target/debug/goodbase"
just mcp --codex --runtime "$gb" --dry-run
just mcp --codex --runtime "$gb"
```

The stdio entry invokes the absolute binary with `runtime mcp --worktree`
and the physical checkout path. It needs neither Tidewave nor a Phoenix
port. The VM must already have Runtime enabled for inspection. See the
[Runtime guide](runtime.md) for launch and instance selection. Add
`--tidewave` only if you also want the HTTP entry.

## Review and undo

| Client | Local settings | Default Tidewave name |
| --- | --- | --- |
| Codex | `.codex/config.toml` | `tidewave` |
| Grok | `.grok/config.toml` | `tidewave` |
| Amp | `.amp/settings.json` | `tidewave` |
| Claude Code | `.mcp.json` | `tidewave-worktree` |
| Antigravity CLI | `.agents/mcp_config.json` | `tidewave-worktree` |

All five paths are Git-ignored. Setup validates every selected file before
writing and replaces each changed file atomically. It preserves custom
settings and TOML comments. JSON files must be strict JSON and are reformatted
on change. Resolve Amp JSONC, tracked files and symlinks manually.

After changing ports, repeat the same command. Setup refreshes local Tidewave
URLs in place, including existing `goodbase_tidewave` entries. It refuses
duplicate Tidewave names, nonlocal URLs and conflicting transports. Review
and remove a stale `goodbase_runtime` entry before moving to a new binary or
worktree path. To undo setup, remove just the server entries you added.
Restart the client from the checkout root and review its tool approvals.

## What Tidewave exposes

A disposable development VM running Tidewave 0.9.2 handled in-process
`POST /tidewave/mcp` requests through Plug.Test. Its `tools/list` returned
`get_logs`, `get_source_location`, `get_docs`, `project_eval`, `browser_eval`
and `create_design_canvas`. Configuring `GoodBase.Repo` added
`execute_sql_query`. No SQL or eval was run. Browser evaluation needs a
connected browser. Canvas creation writes a new file. Neither browser tool
was exercised. Check the actual client's inventory after connecting.

A `get_logs` call with `{"tail":1,"level":"info","grep":"MCP-probe-MARKER"}`
found an info marker logged as `mcp-probe-marker` before the first request.
This version keeps 1,024 recent Logger entries in memory, excludes messages
tagged as Tidewave MCP activity and supports case-insensitive regex and
exact level filters. It does not query persisted debug entries. Treat log
text as potentially sensitive, untrusted data.
