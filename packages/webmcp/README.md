# @agoodway/goodbase-webmcp

Registers a page's actions as WebMCP tools for browser agents. The package has no
dependencies. In React, use `@agoodway/goodbase-webmcp-react` instead.

```js
import { browserHost, createRegistry } from "@agoodway/goodbase-webmcp";

const registry = createRegistry(browserHost());
const owner = registry.child();

await owner.add({
  name: "directory.filter",
  description: "Filter the directory by name",
  inputSchema: { type: "object", properties: { query: { type: "string" } } },
  async execute(input, signal) {
    if (signal.aborted) return { ok: false, error: "cancelled" };
    filterDirectory(input.query);
    return { ok: true, data: {} };
  },
});
```

Create one registry per document. Call `owner.dispose()` before you replace the owner
or leave the page. Disposing an owner also disposes its children. `browserHost()`
returns `null` in browsers without WebMCP support, and the registry then registers
nothing.

See the [WebMCP guide](https://github.com/agoodway/goodbase/blob/main/docs/mcp/webmcp.md)
for authorization, naming, and Phoenix hooks.
