# @agoodway/goodbase-webmcp-react

React bindings for `@agoodway/goodbase-webmcp`. Mount `WebMCPProvider` inside the
authenticated route and include the user, account, and permissions in `scopeKey`.
When the key changes, the provider replaces every registered tool.

```tsx
import { WebMCPProvider, useWebMCPTool } from "@agoodway/goodbase-webmcp-react";

function DirectoryFilter({ onFilter }: { onFilter: (query: string) => void }) {
  useWebMCPTool({
    name: "directory.filter",
    description: "Filter the directory by name",
    inputSchema: { type: "object", properties: { query: { type: "string" } } },
    async execute(input) {
      onFilter(String(input.query ?? ""));
      return { ok: true, data: {} };
    },
  });
  return null;
}

<WebMCPProvider scopeKey={JSON.stringify([user.id, account.id, permissions])}>
  <DirectoryFilter onFilter={setQuery} />
</WebMCPProvider>
```

`useWebMCPWrite` asks the user to confirm the input, then calls `submit` once with an
idempotency key. Your endpoint must authorize the request, deduplicate the key, and
audit the change.

See the [WebMCP guide](https://github.com/agoodway/goodbase/blob/main/docs/mcp/webmcp.md)
for the full setup.
