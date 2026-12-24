# Keep both board versions readable

A host can save `show_board` from `tools/list` on one replica and request its
HTML from another replica long after discovery. Serve both URIs everywhere
before you link v2. Keep the same tool name, `{}` input, and notes result for
both boards. A rollback points the tool back to v1 while hosts that saved v2 can
still read v2.

## Give each URI its own HTML

Start in a release copy of the generated notebook with the original `view.json`
and the exact HTML shipped as v1. Recover that file from the last release if
needed, and do not rebuild it from newer source. Save it under a versioned name,
then build v2 from the new source with `ui://notes/board-v2.html` as the `uri`
in `view.json`. From the repository root:

```sh
client=clients/mcp-apps/notebook/show_board
assets=app/apps/notebook/priv/mcp_apps
cp "$assets/show_board.html" "$assets/show_board_v1.html"
(cd "$client" && bun install --frozen-lockfile && bun run build)
cp "$assets/show_board.html" "$assets/show_board_v2.html"
```

Any MCP Apps host can read either version. If v2 adds ChatGPT note links
instead, build it with the optional
[browser builder](https://github.com/agoodway/goodbase-plugin-chatgpt/blob/main/test/navigation_integration/check)
and copy its staged HTML in place of the portable build:

```sh
client="$PWD/clients/mcp-apps/notebook/show_board"
browser=../goodbase-plugin-chatgpt/browser
(cd "$client" && bun install --frozen-lockfile)
(cd "$browser" && bun install --frozen-lockfile && bun run build:enhanced "$client" ui://notes/board-v2.html src/navigation/index.ts)
cp "$browser/dist/notebook/show_board/show_board.html" app/apps/notebook/priv/mcp_apps/show_board_v2.html
```

Keep both versioned HTML files and both manifests as release artifacts, and use
those same files through the switch and rollback. The generated preview uses the
unversioned `show_board.html` and `view.json` pair. In a preview copy, use the
pair for the version you are testing. Neither versioned resource below reads
that preview file.

## Register both resources on the same component

In `app/apps/notebook/lib/notebook/mcp/show_board_tools.ex`, keep the aliases,
the `show_board` `access` rule, and the tool unchanged. Replace the generated
`__mcp_app_assets__/0` function, the old resource, and its `access` rule with
the code below inside `Notebook.MCP.ShowBoardTools`. The example allows any
member with `mcp:read`. If your product requires a permission, apply it to both
resources. Keep any product-specific CSP, domain, and permissions with the
matching view.

```elixir
  @doc false
  @spec __mcp_app_assets__() :: [{atom(), String.t()}]
  def __mcp_app_assets__, do: [{:notebook, "show_board_v1"}, {:notebook, "show_board_v2"}]

  access "ui://notes/board-v1.html", scope: :read, permission: nil

  resource "ui://notes/board-v1.html", "Portable board" do
    mime_type("text/html;profile=mcp-app")
    read(fn %{uri: uri}, state -> board_view(uri, "show_board_v1", state) end)
  end

  access "ui://notes/board-v2.html", scope: :read, permission: nil

  resource "ui://notes/board-v2.html", "Board with navigation" do
    mime_type("text/html;profile=mcp-app")
    read(fn %{uri: uri}, state -> board_view(uri, "show_board_v2", state) end)
  end

  defp board_view(uri, asset, state) do
    case View.read(:notebook, asset) do
      {:ok, html} ->
        ui = %{"csp" => %{"connectDomains" => [], "resourceDomains" => []}, "permissions" => %{}}
        {:ok, MCPResult.view(uri, html, ui), state}

      {:error, _reason} ->
        code = ErrorCodes.resource_not_found(Arbor.MCP.Server.Context.current().era)
        {:error, Error.protocol_error(code, "View unavailable"), state}
    end
  end
```

The asset names are fixed OTP file stems, not new tools or browser projects. Run
`(cd app && mix goodbase.mcp.check_assets)` before packaging. If a file is
missing, restore the matching artifact because a fresh build cannot recreate the
v1 file.

## Switch discovery without moving either resource

| Release | `show_board` `_meta.ui.resourceUri` | `resources/read` must serve |
| --- | --- | --- |
| Prepare and keep for rollback | `ui://notes/board-v1.html` | v1 and v2 |
| Switch after every replica runs the prepared release | `ui://notes/board-v2.html` | v1 and v2 |
| Roll back to the prepared release | `ui://notes/board-v1.html` | v1 and v2 |

The prepared release already lists both URIs in `resources/list`. If hosts read
from `resources/list` independently of the tool, switch traffic to a fully
prepared pool at once. Otherwise a host can discover v2 on a prepared replica
and request it from a v1-only replica.

Change only the tool's `resourceUri` in the component. Do not globally replace
the URI or regenerate the component. If you use the optional ChatGPT
[launch provider](https://github.com/agoodway/goodbase-plugin-chatgpt/blob/main/test/navigation_integration/check),
it follows the tool link and opens v2 after the switch. Check any explicit
metadata targets separately. Never roll back to a v1-only image while a host can
still request v2.

In the generated HTTP test, exercise both URI and asset pairs instead of reading
`show_board.html`. At each step, check `tools/list`, then read both saved URIs
directly with an authorized account. Compare each returned URI, MIME type, and
decoded HTML against the original build. Repeat with a token that lacks
`mcp:read` and expect both reads to fail. The
[navigation check](https://github.com/agoodway/goodbase-plugin-chatgpt/blob/main/test/navigation_integration/check)
runs this example with the ChatGPT v2 build against a disposable account
endpoint.

Retire an old version only after hosts have refreshed their saved definitions,
outstanding reads have drained, and you no longer need the rollback. If you
cannot verify that, keep both versions. Remove the retired file, asset
declaration, resource, `access` rule, and any metadata targeting it together.
Use a fresh URI for the next HTML change.
