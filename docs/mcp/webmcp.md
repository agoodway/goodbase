# WebMCP in Goodbase

WebMCP is experimental and off by default. A mounted page can offer a browser
agent a reversible UI action, an authorized read, or a write that waits for
user review. Keep ordinary controls usable without a browser host. WebMCP has
its own opt-in flag and needs no OAuth MCP server, new HTTP route, token, or
polyfill. It never enumerates DOM forms or MCP tools.

## Expose a LiveView read

Implement `GoodBase.WebMCP.Provider` in your umbrella app. Pick a unique tool
name, a permission from the `GoodBase.Authorization` catalog, and a small JSON
projection. The example below counts email matches among the account's first
200 members using the current scope and returns only the count.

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

The executor validates flat closed objects with string, integer, and boolean
fields, optional enums, required keys, and string `maxLength`. Validate domain
rules inside the provider, and keep read callbacks free of side effects.

Register the module and filter tool arguments in `app/config/user_app.exs`,
then restart the app. At debug level, Phoenix logs `webmcp:call` parameters
before the LiveView hook runs. Adding `"args"` hides the entire argument map
across the app for every key containing `args`, case-sensitively. Because
`:filter_parameters` replaces the upstream list, keep Goodbase's existing
entries, including `"auth_value"`, and any filters your app added. If you use a
`{:keep, ...}` allowlist, exclude `"args"` and every tool input key. Phoenix
checks nested keys too, so allowing `"q"` can expose a search query in logs.

```elixir
config :phoenix, :filter_parameters, ["password", "secret", "token", "code", "auth_value", "args"]
config :goodbase, GoodBase.WebMCP, enabled: true
config :goodbase, :extra_webmcp_components, members: MyApp.MemberTools
```

In a `GoodBaseWeb.BrowserRouter` account page, call
`GoodBaseWeb.WebMCP.Live.attach/3` once in `mount/3` after loading the account
scope. Keep the allowlist on the server.

```elixir
socket = GoodBaseWeb.WebMCP.Live.attach(socket, ["members.count_visible"])
{:ok, socket}
```

Mount the `GoodBaseWebMCP` hook in that view with a stable element ID. Provide
your own permission revision assign and change `data-webmcp-key` whenever the
user, account, page, or permissions change.

```heex
<div id="member-tools" phx-hook="GoodBaseWebMCP"
     data-webmcp-key={"members:#{@current_scope.user.id}:#{@current_account.id}:#{@permission_revision}"}>
</div>
```

`data-webmcp-key` controls registration lifetime. The server reloads membership
and permissions from the database on every acknowledged `webmcp:list` and
`webmcp:call` event. Superadmin, impersonated, execution, and locked-membership
sessions cannot use server WebMCP tools. A revoked tool can stay visible in the
host until rediscovery, but calling it returns `unavailable`. Disconnect, DOM
removal, and key changes dispose the old owner, and reconnection discovers
tools again. Calls time out after ten seconds without retry. Cancellation
discards late results and does not undo server work.

## Extend WebMCP through Goodbase hooks

Register a provider directly through `:extra_webmcp_components` or
`config :goodbase, GoodBase.WebMCP, providers: [...]`. To let a host extension
select a provider at boot, register its trusted ID in
`GoodBase.CatalogContributions` and return that ID from a `GoodBase.Hooks`
handler. Use one registration path per module. Boot rejects unknown IDs,
overlapping registrations, duplicate tool names, and invalid descriptors before
publishing the catalog.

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

Restart the app after changing registration. Feature flags, page allowlists,
and current permissions still apply. All four hooks use version 1.

| Hook | Kind and scope | When it runs | Payload |
| --- | --- | --- | --- |
| `webmcp.tools` | Installation contribution, host only | At catalog assembly | Empty input, returns a list of trusted IDs |
| `webmcp.call` | Account check | After authorization and input validation on reads and proposals, and again at confirmation | `tool`, `read_only` |
| `webmcp.write` | Account check | Under the account lock before a confirmed write | `tool` |
| `webmcp.write.completed` | Account event | Staged in the write transaction for live or durable delivery after commit | `tool`, `write_id` |

Host and enabled plugin handlers can narrow account access. Return `:ok` to
allow a call or `{:error, reason}` to veto it. A failed check returns
`unavailable` to the browser. Checks must have no side effects. Read the
current scope from `invocation.context.scope`. Inputs and results stay inside
the provider boundary, so enforce value-specific rules in the domain operation
where other callers run them too.

Register an observer with kind `:emit` and mode `:live` or `:durable` using
your installation's hook delivery adapter. A staging failure rolls back the
mutation, the receipt, and queued notifications. Deduplicate durable effects by
`write_id`. The [integration test](../../app/apps/goodbase/test/goodbase/web_mcp_hooks_test.exs)
shows a complete provider and PgFlow observer. These hooks apply only to server
tools. Local browser actions and React SDK calls manage their own lifecycles.

## Submit a LiveView form

A write tool creates a pending proposal instead of mutating right away. The
browser receives `{"ok":true,"data":{"status":"pending_confirmation"}}`, and
the page displays the account, operation, and exact values. Only clicking
Submit runs the provider. The agent receives no confirmation tool and no
submission token. Clicking Cancel discards the proposal, and the page reports
the result separately.

Run `cd app && mix ecto.migrate` before enabling writes, and keep the
`:filter_parameters` list above. Register your provider the same way as a read
tool and enable both flags.

```elixir
config :goodbase, GoodBase.WebMCP, enabled: true, writes_enabled: true
config :goodbase, :extra_webmcp_components, settings: MyApp.SettingsTools
```

Set `read_only: false` on the descriptor and assign the write permission from
the authorization catalog. Reuse the same domain validation and mutation that
your ordinary form calls. The [working provider and form](../../scripts/webmcp/fixture/run.exs)
update an account time zone. In the LiveView, pass write tool names through the
`:writes` option.

```elixir
{:ok, GoodBaseWeb.WebMCP.Live.attach(socket, [], writes: ["demo.set_zone"])}
```

Keep the `GoodBaseWebMCP` hook above and render the review component once,
outside other forms.

```heex
<GoodBaseWeb.WebMCP.Live.review pending={@webmcp_review} />
```

A proposal stays valid for two minutes on that LiveView. A second proposal
cannot replace it while it is active, and a route patch clears it. Submission
rechecks the current user, account, membership, page permissions, and
descriptor. The callback receives the original server-held values. Include any
target ID and expected version in those values and check them in the provider
instead of inferring the target from a mutable selection. Keep secrets out of
the review. Goodbase rejects encoded inputs over 8 KiB or containing Unicode
bidirectional control characters.

Call the same account-scoped context function that the regular form calls.
WebMCP acquires the account write lock before calling the provider, so the
context function can run its own guarded transaction without upgrading a shared
lock. Account permission refreshes wait for the outermost managed transaction
to commit.

The provider call, a unique receipt row in `webmcp_writes`, and the Goodbase
audit event share one database transaction. The receipt records the tool name,
actor, account, and timestamp without arguments or results. Use transactional
database writes or an outbox for external work because a rollback cannot undo
an external request. Each approved proposal is a separate operation.

## Submit through the React SDK

Inside `WebMCPProvider`, call `useWebMCPWrite` for short, non-sensitive forms.
The helper asks the user to confirm via `window.confirm` with the description,
tool name, account label, and JSON values. It rejects blank account labels,
prompts over 512 characters, and prompts containing Unicode bidirectional
control characters. Supply your own authenticated SDK operation in `submit`.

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

In this example, `saveZone` stands for a product endpoint call. That endpoint
must validate input, authorize the current account, deduplicate
`idempotencyKey`, and audit the write. `useWebMCPWrite` handles only
confirmation and callback execution. Neither the LiveView helper nor the React
SDK automatically submits arbitrary DOM forms.

## Register a local action

### LiveView

Export `webMCPHooks(createOwner)` from
`app/apps/goodbase_web/assets/js/user_app.js` and return a map of LiveView
hooks. The [working example](../../scripts/webmcp/fixture/user_app.js)
registers `demo.filter` on mount and reconnect. Calling `createOwner()` gives
each hook instance a child of the document registry used for server reads. The
Phoenix asset build uses only the vendored modules in `app/`. Local actions
work independently of the server flag and `GoodBaseWeb.WebMCP.Live.attach/3`.

Mount the example on a static list. A query of `Ada` hides Grace, and passing
an empty string shows both rows again.

```heex
<ul id="names" phx-hook="DirectoryFilter" phx-update="ignore">
  <li>Ada</li>
  <li>Grace</li>
</ul>
```

Call `dispose()` on the owner in both `disconnected` and `destroyed`. When a
list belongs to a specific account or selection, include that context in the
element's ID so Phoenix replaces the hook element and resets local filter state
on context changes. Mount the hook only where the user is allowed to run the
action.

### React

In the SPA, mount `WebMCPProvider` inside the authenticated route where the
current account and user are loaded. Unmount it on logout and omit it during
impersonation or superadmin sessions.

```tsx
import { WebMCPProvider, useWebMCPWrite } from "@agoodway/goodbase-webmcp-react";

const key = JSON.stringify([user.id, account.id, permissionRevision]);
return (
  <WebMCPProvider scopeKey={key}>
    <Directory key={key} />
  </WebMCPProvider>
);
```

See the [runnable filter](../../scripts/webmcp/fixture/filter.tsx) for a
`useWebMCPTool` example. `WebMCPProvider` replaces registrations whenever
`scopeKey` changes, and keying the child resets its local state as well. Nest
providers for shorter lifetimes such as a row selection. For reads, call your
authenticated SDK with the abort signal and check `signal.aborted` before
updating component state.

### Standalone JavaScript

For a custom JavaScript hook, call `createRegistry(browserHost())` from
`@agoodway/goodbase-webmcp` once per standalone document. Create a child owner
with `registry.child()`, register each tool with `await owner.add(tool)`, and
call `owner.dispose()` before replacing the owner or leaving the page.
Disposing a parent disposes all descendants. On pages that already have
`WebMCPProvider` or the LiveView hook binding, reuse that registry instead of
creating another.

## Verify and troubleshoot

Run `scripts/webmcp/verify` after Mix and Bun workspace setup with PostgreSQL,
Node, Playwright on `PATH`, and Chromium available. Set `CHROMIUM` to choose a
specific browser executable. The script uses the Mix test database partition
`_webmcp_h` by default, a loopback server on a dynamic port, and sandboxed
fixtures. The [disposable app](../../scripts/webmcp/fixture/run.exs) signs in
through Phoenix and connects over a real LiveView socket. Bun builds only the
separate React demo. Phoenix ships a vendored copy of the shared runtime under
`app/apps/goodbase_web/assets/js/vendor/webmcp/`. After changing
`packages/webmcp/src/`, run `scripts/webmcp/sync` and
`scripts/webmcp/sync --check`.

- Recording host verification on Chromium 158.0.8127.107 passed discovery,
  account isolation, invocation, disconnect and reconnect, stale-call
  cancellation, route teardown, revocation, disablement, clean reload, OAuth
  protected-resource metadata comparison, a local LiveView filter alongside the
  server read, and React filtering without network requests. The write checks
  cancelled a proposed time-zone change, submitted a fresh proposal, and
  verified the database row and `webmcp_writes` receipt. React approval and
  cancellation used a `localStorage` callback in place of a product endpoint.
  Ordinary LiveView events worked without a browser host and sent no discovery
  traffic.
- Native browser support remains unverified. On secure localhost, Chromium
  158.0.8127.107 lacked the [draft](https://webmachinelearning.github.io/webmcp/)
  `window.toolManager.registerTool` by default, with
  `--enable-experimental-web-platform-features`, and with
  `--enable-blink-features=WebMCP`. Flagged runs exposed only
  `document.modelContext.registerTool`, which this adapter does not use. Native
  discovery, invocation, and teardown require a browser that implements
  `window.toolManager.registerTool`.

If discovery returns no tools, verify that a host was present at page load, the
hook is mounted, `enabled: true` is set, the tool is in the page allowlist, and
the user holds the required permission. A malformed provider or duplicate tool
name suppresses the entire catalog. Check server logs for registration warnings
and subscribe to `[:goodbase, :web_mcp, :call]` telemetry, which reports
duration, outcome, and known tool name. Keep inputs, outputs, and exceptions
out of diagnostics.

## Roll back

To stop LiveView writes while keeping reads active, set
`writes_enabled: false`. For a full rollback, set `enabled: false` on
`GoodBase.WebMCP`, remove the provider entry or set its key to `false` such as
`members: false`, and remove both `GoodBaseWeb.WebMCP.Live.attach/3` and the
DOM hook. Remove local tool hooks and React provider mounts separately. Restart
the server and reload a fresh document to verify zero registrations. Leave
OAuth MCP settings unchanged.
