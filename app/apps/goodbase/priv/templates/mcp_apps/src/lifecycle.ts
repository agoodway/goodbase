import { App } from "@modelcontextprotocol/ext-apps";
import type { mount } from "./main";

type Board = ReturnType<typeof mount>;
type Feature = {
  install(app: App, board: Board): () => void | Promise<void>;
  connected?(app: App, board: Board): void;
};

export async function start(
  tool: string,
  mountBoard: typeof mount,
  feature?: Feature,
) {
  const root = document.getElementById("root");
  if (!root) throw new Error("Missing board root");

  const app = new App(
    { name: tool, version: "1.0.0" },
    { availableDisplayModes: ["inline", "fullscreen"] },
    { autoResize: false },
  );
  const board = mountBoard(app, root, tool);
  let uninstall: ReturnType<Feature["install"]> | undefined;
  let stopResize: (() => void) | undefined;
  let closing: ReturnType<typeof dispose> | undefined;

  function teardown() {
    closing ??= dispose();
    return closing;
  }

  function onPageHide(event: PageTransitionEvent) {
    if (!event.persisted) void teardown();
  }

  async function dispose() {
    window.removeEventListener("pagehide", onPageHide);
    stopResize?.();
    // ext-apps 1.7.5 disconnects its observer but leaves a queued frame behind.
    app.sendSizeChanged = async () => {};
    try {
      await uninstall?.();
    } finally {
      // Closing inside the request handler aborts the SDK's teardown reply.
      setTimeout(() => {
        if (app.transport) void app.close();
      }, 0);
      board.dispose();
    }
    return {};
  }

  try {
    uninstall = feature?.install(app, board);
    app.onteardown = teardown;
    window.addEventListener("pagehide", onPageHide);
    await app.connect();
    if (closing) return;
    board.connected();
    feature?.connected?.(app, board);
    stopResize = app.setupSizeChangedNotifications();
  } catch {
    if (closing) return;
    await teardown();
    root.textContent = "Could not connect. Ask in chat to reload the board.";
  }
}
