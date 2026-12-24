# Ask for input with an MCP form

An MCP `2026-07-28` tool can pause for a form and finish on a second
`tools/call`. Arbor MCP `2.0.0-rc.10` handles this multi-round-trip request, or
MRTR. The host renders the form, so you need no HTML view and no database table
of pending requests.

The [time zone example](../../../app/apps/goodbase/test/goodbase/mcp/time_zone_tools_helper.exs)
asks for one string and updates the current account only after the user accepts
the form. It runs only in tests. To run it from `app/`:

```sh
mix test apps/goodbase/test/goodbase/mcp/mrtr_test.exs
```

The [lifecycle tests](../../../app/apps/goodbase/test/goodbase/mcp/mrtr_test.exs)
use Goodbase's mounted Arbor runtime, a fresh 32-byte key per test, and a
transactional database sandbox. They pass the user and account context directly
to `Arbor.MCP.HttpPlug`.

## Configure a key only for tools that pause

Text-only installations need no key. For a product that uses MRTR, load a
dedicated, base64-encoded 32-byte random secret in `app/config/user_app.runtime.exs`:

```elixir
import Config

key = System.fetch_env!("MCP_REQUEST_STATE_KEY") |> Base.decode64!()

config :arbor_mcp, :request_state,
  active_key_id: "v1",
  keys: %{"v1" => key},
  ttl_seconds: 300
```

Use the same key ring on every node. When rotating keys, keep the old key in
`keys` until outstanding requests expire. Never log keys or `requestState`. The
example above fails at boot if `MCP_REQUEST_STATE_KEY` is missing. If you use
coordinated deployments, guard secret fetches in `user_app.runtime.exs` with
`System.get_env("GOODBASE_OFFLINE_PLAN") != "1"`. Without the `:request_state`
block, Goodbase still starts, and Arbor returns JSON-RPC `-32603` if a tool
tries to issue a form without a key. To check the loaded key ring at startup,
call `Arbor.MCP.Server.RequestState.validate_configuration/0` from your product
application and require `:ok`.

## Resume the original call

Adapt the example as a `GoodBase.MCP.Tools` component in your own app and
register it under its own key, such as
`config :goodbase, :extra_mcp_components, "my_app.set_time_zone": MyApp.MCP.TimeZoneTools`.
`set_time_zone` requires `mcp:write` and `account:manage` on every call. Send
these `tools/call` params to the account's MCP endpoint:

```json
{
  "name": "set_time_zone",
  "arguments": {},
  "_meta": {
    "io.modelcontextprotocol/protocolVersion": "2026-07-28",
    "io.modelcontextprotocol/clientCapabilities": {"elicitation": {"form": {}}}
  }
}
```

MCP `2026-07-28` treats `{"elicitation": {}}` as support for standard forms,
matching the explicit `form` declaration above. Keep the same capability
declaration when you resume the call. If the client omits `elicitation` or
advertises only `url`, the tool directs the user to account settings in text and
makes no change.

For clients that support forms, the tool returns
`{:ok, Arbor.MCP.Server.Result.input_required(requests, step), state}`. Arbor
seals the step into `result.requestState` and sets `result.resultType` to
`input_required`. The host reads `result.inputRequests.zone`, which is an
`elicitation/create` request with `mode: "form"` and a `requestedSchema` that
requires `time_zone`.

To resume, use a new JSON-RPC ID, keep the original params, and add
`requestState` and `inputResponses` to them. Copy the opaque `requestState` from
the first result unchanged:

```json
{
  "requestState": "<value from the first result>",
  "inputResponses": {
    "zone": {"action": "accept", "content": {"time_zone": "America/Chicago"}}
  }
}
```

Arbor verifies the continuation against the caller, account, request, and
response IDs. The tool checks `Arbor.MCP.Server.Context.request_state/0` for the
expected step before it trusts `Arbor.MCP.Server.Context.input_responses/0`.
Arbor also permits responses without sealed state, so an answer alone cannot
authorize a write. `GoodBase.Accounts.update_account_settings/2` validates the
time zone and rechecks permission in the database using
`GoodBase.MCP.Context.current().scope`.

For `{"action": "decline"}` or `{"action": "cancel"}`, send no `content` field.
Neither action writes to the database. Invalid input, invalid state, and lost
permission also leave the account unchanged. Start a new call to correct an
answer because Goodbase's default Arbor replay cache rejects a second use of the
same continuation on that runtime. The cache is local to one node, so do not
rely on it for exactly-once writes across restarts or nodes.
