# Give an MCP tool an interactive view

`show_board` returns the same notes to every authorized caller. A text client
can read the titles. A compatible MCP Apps host can also open the board,
select a note and refresh it in place. The example needs no vendor add-on,
SPA or Docker build.

## Generate a read-only board

Start with a [configured Goodbase checkout](../../GETTING_STARTED.md) and Bun
1.4.5. These commands assume a fresh product. If you already have a product
app, skip `goodbase.gen.app` and substitute your app name throughout.

```sh
cd app
mix goodbase.gen.app notebook
mix goodbase.gen.mcp_tool show_board --app notebook --view ui://notes/board-v1.html --interactive
cd ..
```

Add the registration the generator prints to `app/config/user_app.exs`.
Each tool gets its own `app.tool` key. Leave existing registrations in place
so each environment keeps its own components. The guard keeps `show_board`
out of the shared test server because Goodbase's fixtures already define it.
The generated HTTP test registers the board on its own server.

```elixir
if config_env() != :test do
  config :goodbase, :extra_mcp_components, "notebook.show_board": Notebook.MCP.ShowBoardTools
end
```

Build before running the HTTP test. From the repository root:

```sh
(cd clients/mcp-apps/notebook/show_board && bun install --frozen-lockfile && bun run build && bun run typecheck && bun test)
(cd app && mix goodbase.mcp.check_assets && mix test apps/notebook/test/notebook/mcp/show_board_tools_test.exs)
(cd clients/mcp-apps/notebook/show_board && bun run preview)
```

Open the URL the preview prints. Select **Pack samples**, press Escape to
return to the list, then choose **Refresh**. The default fixture repeats the
same result. To replay changes, pass `--fixture path/to/replay.json` with
a JSON object containing a nonempty `results` array of MCP tool results.
The host repeats the last one.

## Connect the board to your account

The generated component in `app/apps/notebook/lib/notebook/mcp/show_board_tools.ex`
returns one example note. Replace it with a query using
`GoodBase.MCP.Context.current().scope`. Keep string IDs and titles, and pass
`%{notes: notes}` to `GoodBase.MCP.Result.ok/1` so the text and structured
results agree. Keep the tool read-only: Refresh asks the host to call
`show_board` again with `{}`. Without call support the board directs users
back to chat.

The tool and the `ui://` resource each have an `access` rule. Both require
`mcp:read` in this example. Set any additional role permission on each rule
that needs it. A host without `text/html;profile=mcp-app` support sees no
view link. An explicit read still checks the caller's current permissions.

Restart Phoenix after registering the component. To try a running product,
set `MCP_TOKEN` in the preview process's environment to an account-scoped
OAuth token with `mcp:read`. Run this in the generated browser directory,
substituting your host and account slug:

```sh
bun run preview --endpoint https://example.org/accounts/my-account/mcp
```

The development host keeps the token outside the iframe. Never put tokens
or account data in the browser build. Rebuild after editing `src/`. Deploy
the [built HTML and versioned URI together](build.md).

## Upgrade existing tools

Text tools and static `--view` resources need no Bun step. To migrate a static
view, generate a new tool in a disposable checkout and port your existing
query and access rules. Use a new URI for changed HTML. Keep the previous
URI and asset together for rollback.

**New ChatGPT registrations require explicit OAuth callbacks.** If you accept
them, [add the callbacks](https://github.com/agoodway/goodbase-plugin-chatgpt/blob/main/docs/chatgpt/oauth.md) before upgrading. Existing grants
continue to work. This setting is independent of the ChatGPT plugin.

## Verify the portable path

From the repository root with Goodbase's test PostgreSQL setup, Bun, Node,
npm, `playwright` on `PATH` and Chromium (`CHROMIUM` can name the executable):

```sh
scripts/mcp_apps/portable/check > catalog.json
```

The check generates disposable products without the add-on. It tests OAuth,
tool discovery, text calls and resource reads over MCP `2025-11-25` and
`2026-07-28`. It replays preview fixtures, then uses a real account endpoint
to verify an independent edit, refresh, account isolation and permission loss.
The SDK host uses `2025-11-25`; the iframe negotiates `2026-01-26` separately.
Progress goes to stderr. `catalog.json` contains the six client/protocol
combinations with HTML digests instead of HTML and no credentials or session IDs.

Run [`scripts/mcp_apps/release/check`](build.md#test-the-release-from-a-checkout)
separately to verify the Docker image.
