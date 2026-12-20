import { AppBridge } from "@modelcontextprotocol/ext-apps/app-bridge";
import type { CallToolResult } from "@modelcontextprotocol/sdk/types.js";
import type { openView } from "./source";

export type View = Awaited<ReturnType<typeof openView>>;

export function previewBridge(
  view: View,
  theme: "light" | "dark",
  call: (name: string) => Promise<CallToolResult>,
) {
  // A Client here would enable automatic forwarding, bypassing visibility checks.
  const bridge = new AppBridge(
    null,
    { name: "MCP Apps preview", version: "1" },
    {
      serverTools: view.appTools.length ? {} : undefined,
      sandbox: { csp: view.csp },
    },
    { hostContext: { theme, toolInfo: { tool: view.tool } } },
  );
  let initialized = false;
  let closing = false;
  bridge.onsandboxready = () => {
    bridge.sendSandboxResourceReady({ html: view.html, csp: view.csp });
  };
  bridge.oninitialized = async () => {
    if (initialized || closing || !bridge.getAppVersion()) return;
    initialized = true;
    await bridge.sendToolInput({ arguments: {} });
    if (!closing) await bridge.sendToolResult(view.result);
  };
  bridge.oncalltool = async ({ name, arguments: args }) => {
    if (!initialized || closing || Object.keys(args ?? {}).length) {
      throw new Error(
        "Preview tools accept empty arguments after initialization.",
      );
    }
    if (!view.appTools.includes(name)) throw new Error("Tool unavailable");
    return call(name);
  };

  async function close() {
    if (closing) return;
    closing = true;
    try {
      if (initialized) await bridge.teardownResource({}, { timeout: 2000 });
    } finally {
      await bridge.close();
    }
  }
  return { bridge, close };
}
