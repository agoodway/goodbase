# Give an MCP tool an interactive view

`show_board` returns the same notes to every authorized caller. A text client
can read the titles, and a compatible MCP Apps host can open the board, select a
note, and refresh it in place. This setup needs no vendor add-on, SPA, or Docker
build.

## Generate a read-only board

Start with a [configured Goodbase checkout](../../getting-started.md) and Bun
1.4.5. These commands assume a fresh product. If you already have a product app,
skip `mix goodbase.gen.app` and substitute your app name throughout.

```sh
cd app
mix goodbase.gen.app notebook
mix goodbase.gen.mcp_tool show_board --app notebook --view ui://notes/board-v1.html --interactive
cd ..
```

Add the registration that the generator prints to `app/config/user_app.exs`.
Each tool gets its own `app.tool` key. Leave existing registrations in place so
each environment keeps its own components. The `config_env() != :test` guard
keeps `show_board` out of the shared test server because Goodbase's MCP test
fixtures already define `show_board`. The generated HTTP test mounts the board
on its own server.

```elixir
if config_env() != :test do
  config :goodbase, :extra_mcp_components, "notebook.show_board": Notebook.MCP.ShowBoardTools
end
```

Build the browser bundle before you run the HTTP test. From the repository root:

```sh
(cd clients/mcp-apps/notebook/show_board && bun install --frozen-lockfile && bun run build && bun run typecheck && bun test)
(cd app && mix goodbase.mcp.check_assets && mix test apps/notebook/test/notebook/mcp/show_board_tools_test.exs)
(cd clients/mcp-apps/notebook/show_board && bun run preview)
```

Open the URL that the preview prints. Select **Pack samples**, press Escape to
return to the list, and then choose **Refresh**. The default fixture repeats the
same result. To replay a sequence of changes, pass
`--fixture path/to/replay.json` with a JSON object that has a nonempty `results`
array of MCP tool results. Once the host reaches the end of the array, it
repeats the last entry.

## Connect the board to your account

The generated component in `app/apps/notebook/lib/notebook/mcp/show_board_tools.ex`
returns one example note. Replace it with a query that uses
`GoodBase.MCP.Context.current().scope`. Keep string IDs and titles, and pass
`%{notes: notes}` to `GoodBase.MCP.Result.ok/1` so the text and structured
results match. Keep the tool read-only because Refresh asks the host to call
`show_board` again with `{}`. If a host does not support app tool calls, the
board directs the user back to chat.

The tool and the `ui://` resource each have an `access` rule. Both require
`mcp:read` in this example. Add a role permission to each rule that needs one. A
host that does not advertise `text/html;profile=mcp-app` receives no view link.
Explicit `resources/read` requests still check the caller's current permissions.

Restart Phoenix after you register the component. To test against a running
product, set `MCP_TOKEN` in the preview process environment to an account-scoped
OAuth token with `mcp:read`. Run the preview command in the generated browser
directory with your host and account slug:

```sh
bun run preview --endpoint https://example.org/accounts/my-account/mcp
```

The development host keeps the token outside the iframe. Never place tokens or
account data in the browser build. Rebuild after you edit `src/`, and deploy the
[built HTML and versioned URI together](build.md).

## Upgrade existing tools

Text tools and static `--view` resources need no Bun step. To migrate a static
view, generate a new tool in a disposable checkout and port your query and
`access` rules. Assign a new URI whenever the HTML changes, and keep the
previous URI and asset together for rollback.

New ChatGPT registrations require explicit OAuth callbacks. If you accept
ChatGPT clients, [add the callbacks](https://github.com/agoodway/goodbase-plugin-chatgpt/blob/main/docs/chatgpt/oauth.md)
before upgrading. Existing grants continue to work, and this setting is
independent of the ChatGPT plugin.

## Verify the portable path

From the repository root, run the portable check with Goodbase's test PostgreSQL
setup, Bun, Node, npm, `playwright` on `PATH`, and Chromium available. Set
`CHROMIUM` if you need to select a specific browser executable:

```sh
scripts/mcp_apps/portable/check > catalog.json
```

The check generates disposable products without the ChatGPT plugin. It tests
OAuth, tool discovery, text calls, and resource reads over MCP `2025-11-25` and
`2026-07-28`. It replays preview fixtures, then uses a real account endpoint to
verify an independent edit, refresh, account isolation, and permission loss. The
SDK host uses `2025-11-25`, and the iframe negotiates `2026-01-26` separately.
Progress goes to stderr. `catalog.json` records the six client and protocol
combinations with HTML SHA-256 digests instead of raw HTML, and excludes
credentials and session IDs.

After changing the view template or generators, run the checks for the affected
part. `scripts/mcp_apps/check-template` builds the template in isolation and
needs only Bun. `scripts/mcp_apps/generate/check` generates, builds, and tests a
Notebook and a Planner product, with the same prerequisites as the portable check.

Run [`scripts/mcp_apps/release/check`](build.md#test-the-release-from-a-checkout)
separately to verify the Docker image.
