# Set up MCP clients in a Goodbase checkout

Run these commands from a trusted Git checkout with Python 3.11 or newer,
Bash, and `just`. Setup writes only the selected local settings. It does not
launch the app, run the supplied binary, connect to a server, grant tool
approvals, or set Runtime capture flags.

## Tidewave

**Security warning.** Tidewave can run Elixir and SQL with the development
app's privileges. Use a disposable development database and check which
process owns the port before connecting a client. Keep tool approvals enabled.

```bash
just port
just mcp --codex --amp --tidewave --dry-run
just mcp --codex --amp --tidewave
```

Select clients with `--codex`, `--amp`, `--grok`, `--claude`, or `--antigravity`.
Combine flags or pass `--all` to select all five. Choose `--tidewave`,
`--runtime PATH`, or both. Selecting a client alone never enables Tidewave.

Workie runs the setup hook after assigning a port. Amp orb setup uses the
same opt-in. Both skip configuration unless you set `GOODBASE_TIDEWAVE_CLIENTS`
to a comma-separated list of client names, for example
`GOODBASE_TIDEWAVE_CLIENTS=codex,amp workie begin feat/my-change`.
These hooks configure Tidewave only. For an existing checkout, run
`just mcp --amp --tidewave` or choose the clients you want.

The Tidewave URL is `http://127.0.0.1:PORT/tidewave/mcp`. As with `just port`,
`PORT` in the launch shell takes precedence, followed by the first literal
port found in `app/.env.dev.local`, `app/.env.dev`, `app/.env.local`, and
`app/.env`, then `4000`. Use the same shell settings for setup and `just up`.
Setup never sources env files, so write a numeric port without substitutions.

Setup refuses a port shared with another Git worktree's development settings
or a matching URL in that worktree's local client files. If that happens,
assign a unique `PORT` in `app/.env.dev.local` and check for a shell override.
This check cannot identify a running server or detect independent clones and
unsaved launch overrides.

## Runtime only

Use a trusted Linux CLI build compiled with the `runtime-local` feature and
the `runtime mcp` subcommand. Verify that the build supports `runtime mcp`
before configuring it.

```bash
gb="$PWD/clients/cli/target/debug/goodbase"
just mcp --codex --runtime "$gb" --dry-run
just mcp --codex --runtime "$gb"
```

The stdio entry runs the resolved absolute binary with `runtime mcp --worktree`
and the physical checkout path. It requires neither Tidewave nor a Phoenix
port. The VM must already have Runtime enabled for inspection. See the
[Runtime guide](README.md) for launch flags and instance selection. Add
`--tidewave` only if you also want the HTTP entry.

## Review and undo

| Client | Local settings | Default Tidewave name |
| --- | --- | --- |
| Codex | `.codex/config.toml` | `tidewave` |
| Grok | `.grok/config.toml` | `tidewave` |
| Amp | `.amp/settings.json` | `tidewave` |
| Claude Code | `.mcp.json` | `tidewave-worktree` |
| Antigravity CLI | `.agents/mcp_config.json` | `tidewave-worktree` |

Git ignores all five paths. Setup validates every selected file before writing
and replaces each changed file atomically. It preserves custom settings and
TOML comments. JSON files must contain strict JSON without duplicate keys, and
setup reformats them when it writes changes. Resolve Amp `.amp/settings.jsonc`
files, tracked files, and symlinks manually.

After changing ports, repeat the same command. Setup updates local Tidewave
URLs in place, including existing `goodbase_tidewave` entries. It refuses
duplicate Tidewave names, nonlocal URLs, and conflicting transports. Review
and remove a stale `goodbase_runtime` entry before moving to a new binary or
worktree path. To undo setup, remove the server entries you added. Restart
the client from the checkout root and review its tool approvals.
