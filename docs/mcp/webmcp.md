# WebMCP in Goodbase

**Experimental, off by default.** A mounted page can offer a browser agent a
reversible UI action, an authorized read or a write for user review. Keep ordinary controls usable
without a host. WebMCP has its own opt-in. It needs no OAuth MCP server,
new HTTP route, token or polyfill. It never enumerates forms or MCP tools.

## Expose a LiveView read

In your umbrella app implement `GoodBase.WebMCP.Provider`. Choose a unique
tool name, a catalog permission and a small JSON projection. For example,
to count matches within the account's first page of members, use the
account from the current scope and return only the count.

```elixir
defmodule MyApp.MemberTools do
  @behaviour GoodBase.WebMCP.Provider

  @impl true
  def tools do
    [
      %{
        name: "members.count_visible",
        description: "Count email matches among the first 200 members",
        permission: "members:view",
        read_only: true,
        input_schema: %{
          "type" => "object",
          "properties" => %{"q" => %{"type" => "string", "maxLength" => 80}},
          "required" => ["q"],
          "additionalProperties" => false
        }
      }
    ]
  end

  @impl true
  def call("members.count_visible", %{"q" => query}, scope) do
    case String.trim(query) do
      "" -> {:error, :invalid}
      q ->
        members = GoodBase.Accounts.list_account_members(scope.account.id)
        {:ok, %{"count" => Enum.count(members, &String.contains?(&1.user.email, q))}}
    end
  end
end
```

The executor checks flat closed objects with string, integer and boolean
fields, optional enums, required keys and string `maxLength`. Validate
domain rules inside the provider. Keep read callbacks free of side effects.

Register the module and filter tool arguments in `app/config/user_app.exs`,
then restart the app. At debug level, Phoenix logs `webmcp:call` parameters
before the LiveView hook runs. Adding `"args"` hides the entire argument map.
This affects Phoenix parameter logs across the app for every key containing
`args` (case-sensitive). The list replaces the existing filters, so keep
Goodbase's entries and any filters your app has added. If you use a
`{:keep, ...}` allowlist, exclude `"args"` and every tool input key.
Phoenix checks nested keys too, so allowing `"q"` can expose a search query.

```elixir
config :phoenix, :filter_parameters, ["password", "secret", "token", "code", "args"]
config :goodbase, GoodBase.WebMCP, enabled: true
config :goodbase, :extra_webmcp_components, members: MyApp.MemberTools
```

In a `GoodBaseWeb.BrowserRouter` account page, attach once in `mount/3`
after account scope loading. Keep the allowlist server-side.

```elixir
socket = GoodBaseWeb.WebMCP.Live.attach(socket, ["members.count_visible"])
{:ok, socket}
```

Mount the hook in that view. Give the element a stable ID. Supply your
own permission revision assign and change the key whenever identity,
account, page or permissions change.

```heex
<div id="member-tools" phx-hook="GoodBaseWebMCP"
     data-webmcp-key={"members:#{@current_scope.user.id}:#{@current_account.id}:#{@permission_revision}"}>
</div>
```

The key controls registration lifetime. The server independently reloads
membership and permissions on each acknowledged `webmcp:list` and
`webmcp:call` event. Superadmin and impersonated sessions cannot use these
reads. A revoked tool can remain visible until rediscovery, but calls
return `unavailable`. Disconnect, removal and key changes dispose the old
owner. Reconnection discovers again. Calls time out after ten seconds
without retry. Cancellation discards late results and cannot undo server work.

## Extend WebMCP through Goodbase hooks

Use `:extra_webmcp_components` for a direct registration, or list provider
modules under `config :goodbase, GoodBase.WebMCP, providers: [...]`. To let
a host extension select a provider at boot, register its trusted ID and
contribute that ID through `GoodBase.Hooks`. Choose one registration path per
module. Boot rejects unknown IDs, overlaps, duplicate tool names and invalid
descriptors before publishing a new catalog.

```elixir
# app/config/user_app.exs
config :goodbase, GoodBase.CatalogContributions,
  entries: %{"webmcp.tools" => %{"members" => MyApp.MemberTools}}

config :goodbase, :extra_hook_providers, member_tools: MyApp.MemberHooks
```

```elixir
defmodule MyApp.MemberHooks do
  @behaviour GoodBase.Hooks.Provider
  @behaviour GoodBase.Hooks.Callback
  alias GoodBase.Hooks.Handler

  @impl true
  def handlers do
    [
      %Handler{key: "webmcp.tools", version: 1, kind: :contribute,
               id: "members", callback: __MODULE__}
    ]
  end

  @impl true
  def call(%{key: "webmcp.tools"}, %{}), do: {:ok, [%{"id" => "members"}]}
end
```

Restart after changing registration. The feature flags, page allowlists and
current permissions still apply. All four hooks use version 1.

| Hook | Kind and scope | When it runs | Payload |
| --- | --- | --- | --- |
| `webmcp.tools` | Installation contribution, host only | At catalog assembly | Empty input, returns a list of trusted IDs |
| `webmcp.call` | Account check | After authorization and input validation on reads and proposals, and again at confirmation | `tool`, `read_only` |
| `webmcp.write` | Account check | Under the account lock before a confirmed write | `tool` |
| `webmcp.write.completed` | Account event | Staged in the write transaction for live or durable delivery after commit | `tool`, `write_id` |

Host and enabled plugin handlers can narrow account access. Return `:ok`
to allow or `{:error, reason}` to veto a check. A failed check returns
`unavailable` to the browser. Checks must be side-effect free. Read the
current scope from `invocation.context.scope`. Inputs and results stay
inside the provider boundary. Keep value-specific rules in the domain
operation so other callers enforce them too.

Register an observer with kind `:emit` and mode `:live` or `:durable`
using your installation's hook delivery adapter. A staging failure rolls
back the mutation, receipt and queued notifications. Deduplicate durable
effects by `write_id`. The [integration test](../../app/apps/goodbase/test/goodbase/web_mcp_hooks_test.exs)
shows a complete provider and PgFlow observer. These hooks cover server
tools. Local browser actions and React SDK calls use their own lifecycles.

## Submit a LiveView form

A write tool prepares a proposal. The browser gets
`{"ok":true,"data":{"status":"pending_confirmation"}}` and the page shows
the account, operation and exact values. **Only Submit runs the provider.**
The agent receives no confirmation tool or submission token. Cancel drops
the proposal. The page reports the outcome separately.

Run `cd app && mix ecto.migrate` before enabling writes. Keep the parameter
filters above. Register your provider as for a read and enable both flags.

```elixir
config :goodbase, GoodBase.WebMCP, enabled: true, writes_enabled: true
config :goodbase, :extra_webmcp_components, settings: MyApp.SettingsTools
```

Declare `read_only: false` on the descriptor with the appropriate write
permission. Use the same domain validation and mutation as your ordinary
form. The [working provider and form](../../scripts/webmcp/fixture/run.exs)
change an account time zone. In the view, list write names separately.

```elixir
{:ok, GoodBaseWeb.WebMCP.Live.attach(socket, [], writes: ["demo.set_zone"])}
```

Keep the `GoodBaseWebMCP` hook above and render the review component once
outside other forms.

```heex
<GoodBaseWeb.WebMCP.Live.review pending={@webmcp_review} />
```

A proposal lasts two minutes on that LiveView. A second proposal cannot
replace it during that time. A route patch clears it. Submission checks
the current user, account, membership, page permissions and descriptor
again. The callback receives the original server-held values. Include any
target ID and expected version in those values and check them in the
provider. Never infer the target from a mutable selection. Keep secrets
out of the review. The encoded input limit is 8 KiB.

Call the same account-scoped context function as the regular form. WebMCP
takes the account write lock before calling it, so the function can use its
own guarded transaction without upgrading a shared lock. Account permission
refreshes wait for the outermost managed transaction to commit.

The provider, a unique receipt in `webmcp_writes` and the Goodbase audit
event share one transaction. The receipt records the operation, actor,
account and time without arguments or results. Use transactional database
writes or an outbox for external work. A rollback cannot undo an external
request. A new approved proposal is a new operation.

## Submit through the React SDK

Inside the scoped provider below, use `useWebMCPWrite` for short,
non-sensitive forms. The browser asks for confirmation using the account
label, description, tool name and JSON values. Prompts over 512 characters
are rejected. Supply your own authenticated SDK operation.

```tsx
useWebMCPWrite({
  name: "settings.set_zone",
  description: "Change account time zone",
  account: account.name,
  inputSchema: {
    type: "object", properties: {time_zone: {type: "string"}},
    required: ["time_zone"], additionalProperties: false,
  },
  async submit({time_zone}, signal, idempotencyKey) {
    if (typeof time_zone !== "string") return {ok: false, error: "invalid"};
    await saveZone(account.id, time_zone, {signal, idempotencyKey});
    return {ok: true, data: {}};
  },
});
```

`saveZone` here represents a product operation. Its endpoint must validate
input, authorize the current account, deduplicate the key and record the
write. The React helper only controls the confirmation and callback.
Neither client automatically submits arbitrary DOM forms.

## Register a local action

### LiveView

Export `webMCPHooks(createOwner)` from your product's
`app/apps/goodbase_web/assets/js/user_app.js`. Return a map of LiveView
hooks. The [working example](../../scripts/webmcp/fixture/user_app.js)
registers `demo.filter` on mount and reconnect. Its `createOwner()` gives
each hook instance a child of the same document registry used for server
reads. The Phoenix asset build needs only the vendored modules in `app/`.
Local actions work independently of the server flag and attach helper.

Mount the example on a static list. A query of `Ada` hides Grace. Passing
an empty string restores both rows.

```heex
<ul id="names" phx-hook="DirectoryFilter" phx-update="ignore">
  <li>Ada</li>
  <li>Grace</li>
</ul>
```

Dispose the owner in both `disconnected` and `destroyed`. When the list
belongs to a specific account or selection, replace the hook element on
context changes by including that context in its ID. This also resets local
filter state. Only mount the hook where the user may perform the action.

### React

In the SPA, mount the provider **inside** the authenticated route where the
current account and user are available. Unmount it on logout and omit it
during impersonation or superadmin use.

```tsx
import { WebMCPProvider, useWebMCPWrite } from "@goodbase/webmcp-react";

const key = JSON.stringify([user.id, account.id, permissionRevision]);
return (
  <WebMCPProvider scopeKey={key}>
    <Directory key={key} />
  </WebMCPProvider>
);
```

See the [runnable filter](../../scripts/webmcp/fixture/filter.tsx) for
`useWebMCPTool`. The provider replaces registrations on a scope change.
Keying the child resets its local results too. Nest providers for shorter
lifetimes such as a row selection. For reads, use the existing authenticated
SDK and pass the abort signal through. Check it before updating state.

### Standalone JavaScript

For a custom JS hook, use `createRegistry(browserHost())` from
`@goodbase/webmcp` once per standalone document. Create a child owner with
`registry.child()`, register each tool with `await owner.add(tool)` and
call `owner.dispose()` before replacing it or leaving the page. Parent
disposal includes all descendants. Use the existing provider or LiveView
binding on pages that already own a registry.

## Verify and troubleshoot

Run `scripts/webmcp/verify` after normal Mix and Bun workspace setup with
PostgreSQL, Node, Playwright on PATH and Chromium available. Set `CHROMIUM`
to select an executable. The script uses the Mix test database partition
`_webmcp_h` by default, a loopback server on a dynamic port and sandboxed
fixtures. The [disposable app](../../scripts/webmcp/fixture/run.exs) signs in
through Phoenix and uses a real LiveView socket. Bun builds the separate
React demo only. Phoenix ships a copy of the shared runtime. After changing
that runtime, run `scripts/webmcp/sync` and `scripts/webmcp/sync --check`.

- **Recording host** on Chromium 158.0.8127.107 passed discovery, account
  isolation, invocation, disconnect/reconnect, stale-call cancellation,
  route teardown, revocation, disablement, clean reload, OAuth protected
  resource metadata comparison, a local LiveView filter alongside the server
  read and React filtering without network requests. The write checks
  cancelled a proposed time-zone change, submitted a fresh proposal and
  verified the database and receipt. React approval and cancellation used
  a local storage callback in place of a product endpoint.
  Ordinary LiveView events worked without a host and sent no discovery.
- **Native support remains unverified.** On secure localhost Chromium
  158.0.8127.107 lacked the [draft](https://webmachinelearning.github.io/webmcp/)
  `window.toolManager.registerTool` by default, with
  `--enable-experimental-web-platform-features` and with
  `--enable-blink-features=WebMCP`. Only the flagged runs exposed
  `document.modelContext.registerTool`, which this adapter does not use.
  Native discovery, invocation and teardown need a compatible browser.

If discovery is empty, check host availability at page load, the mounted
hook, the flag, allowlist and permission. A malformed provider or duplicate
catalog name suppresses the entire catalog. Check for registration warnings
and `[:goodbase, :web_mcp, :call]` telemetry with duration, outcome and known
tool name. Keep inputs, outputs and exceptions out of diagnostics.

## Roll back

To stop LiveView writes alone, set `writes_enabled: false`. For a full rollback,
set `enabled: false` on `GoodBase.WebMCP`, remove the provider entry
(or set `members: false`), and remove the LiveView attach and DOM hook
together. Remove local tool/provider mounts separately. Restart and reload
a fresh document to verify zero registrations. Leave OAuth MCP settings alone.
