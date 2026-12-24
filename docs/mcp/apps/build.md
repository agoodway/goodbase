# Package an MCP Apps view

Build each interactive view before you build the Docker image. The Docker
context is `app/`, so the builder sees the generated HTML inside `app/apps/` but
cannot reach `clients/`. Text-only tools and static views need no Bun step.

For the generated `notebook` example, register `Notebook.MCP.ShowBoardTools` in
`app/config/user_app.exs` as the generator prints. Run these commands from the
repository root:

```sh
(cd clients/mcp-apps/notebook/show_board && bun install --frozen-lockfile && bun run build)
docker build -t notebook app/
```

The first command writes `app/apps/notebook/priv/mcp_apps/show_board.html`. If
CI builds the browser project in a separate job, copy that file to the same path
in the Docker job. Repeat this for every declared view. Keep the HTML and its
versioned `ui://` URI together when you deploy or roll back. Rebuild after
source changes because the asset check cannot detect stale HTML.

## The image build checks every declared asset

After compilation, `app/Dockerfile` runs `mix goodbase.mcp.check_assets` before
`mix release goodbase`. The task checks each distinct `{app, tool}` tuple
returned by `__mcp_app_assets__/0` across the account server, the enabled admin
server, and their extra components, including resource owners inside nested
component groups. Register those components in build-time configuration. The
task does not load `runtime.exs`, start the server, or run Bun.

Missing, empty, invalid UTF-8, or oversized files stop the build. The error
names the expected path and the rebuild command. Arbor caps the retained
response, encoded JSON, and HTTP frame at 1 MiB each. Goodbase allows 960 KiB,
or 983,040 bytes, for the HTML both as an Erlang term and as a JSON string,
leaving 64 KiB for the URI, request ID, metadata, and framing. Quotes and
backslashes expand in JSON, so a file can exceed the limit even if it fits on
disk. Trim bundled code or inline data and rebuild. If you add custom metadata,
verify that the full response fits with a real `resources/read` request.

For an earlier check outside Docker, run the task with production dependencies
installed:

```sh
(cd app && MIX_ENV=prod mix goodbase.mcp.check_assets)
```

The release reads the HTML from the product's OTP `priv` directory.
`app/.dockerignore` excludes `apps/*/assets/node_modules/`,
`apps/*/browser/node_modules/`, and `apps/*/browser/dist/`. For an
[isolated navigation build](https://github.com/agoodway/goodbase-plugin-chatgpt/blob/main/docs/chatgpt/README.md),
install the HTML and manifest and update the component and HTTP test in a
release copy. Run only `docker build` after testing that copy because the
portable build would overwrite the staged HTML.

If hosts already know the old URI, [package both versions](rollout.md) before
changing the tool link. Keep the image that serves both versions and links the
old one as your rollback target.

## Test the release from a checkout

Run `scripts/mcp_apps/release/check` with Docker running, Bun, OpenSSL, and the
umbrella's Mix dependencies installed in `app/deps`. The check runs Mix in a
temporary copy of the tracked starter files, so your product registrations and
app selection do not affect generation. It builds a text-only image and checks
that Docker rejects both missing and oversized HTML for the generated board. It
then restores the browser build, builds the image, and starts it against a
disposable PostgreSQL database.

That image includes two views at the 960 KiB limit. One holds 983,034 bytes of
plain text plus six bytes of Erlang external term overhead. The other holds
491,519 double quotes, which double in JSON and fill the budget together with
the two string delimiters.

The check sends authenticated `resources/read` requests over HTTP to the running
release's account endpoint. It compares the SHA-256 digest of each response's
decoded HTML against its input file, including the original browser build. It
publishes no ports and deletes the test containers and image tags on exit.
