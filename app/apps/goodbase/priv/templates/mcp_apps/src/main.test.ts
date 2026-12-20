import { afterEach, expect, test } from "bun:test";
import { App, type AppEventMap } from "@modelcontextprotocol/ext-apps";
import { AppBridge } from "@modelcontextprotocol/ext-apps/app-bridge";
import { InMemoryTransport } from "@modelcontextprotocol/sdk/inMemory.js";
import { Window } from "happy-dom";
import { mount } from "./main";

type Result = AppEventMap["toolresult"];
const pack = { id: "n1", title: "Pack samples" };
const call = { id: "n2", title: "Call Lee" };
function result(...notes: unknown[]): Result {
  return { content: [], structuredContent: { notes } };
}

const cleanups: (() => Promise<void>)[] = [];
afterEach(async () => {
  for (const cleanup of cleanups.splice(0)) await cleanup();
});

// Drain both sides of the in-memory SDK transport before inspecting the DOM.
const flush = () => new Promise<void>((resolve) => setImmediate(resolve));

async function setup(canCall = true) {
  const browser = new Window();
  const root = browser.document.body as unknown as HTMLElement;
  const info = { name: "test", version: "1" };
  const host = new AppBridge(null, info, canCall ? { serverTools: {} } : {}, {
    hostContext: { theme: "dark" },
  });
  const app = new App(info, {}, { strict: true, autoResize: false });
  const board = mount(app, root, "list_notes");
  const [client, server] = InMemoryTransport.createLinkedPair();
  cleanups.push(async () => {
    board.dispose();
    await app.close();
    browser.close();
  });

  const calls: { name: string; args: unknown }[] = [];
  let respond: () => Promise<Result> = async () => result(pack, call);
  host.oncalltool = (params) => {
    calls.push({ name: params.name, args: params.arguments });
    return respond();
  };
  await host.connect(server);
  await app.connect(client);
  board.connected();
  const action = root.querySelector<HTMLButtonElement>("header button");
  if (!action) throw new Error("Missing load control");
  return {
    root,
    board,
    host,
    action,
    calls,
    browser,
    reply(fn: typeof respond) {
      respond = fn;
    },
    deferReply() {
      let finish!: (value: Result) => void;
      const pending = new Promise<Result>((resolve) => {
        finish = resolve;
      });
      respond = () => pending;
      return finish;
    },
    async initial(data: Result) {
      await host.sendToolInput({ arguments: {} });
      await host.sendToolResult(data);
      await flush();
    },
  };
}

test("the latest early selection wins, Escape restores focus and titles stay text", async () => {
  const { root, board, calls, initial, browser } = await setup();
  board.select(pack.id);
  board.select(call.id);
  await initial({
    ...result({ ...pack, title: "<i>Pack</i>" }, call),
    _meta: { private: "hidden" },
  });
  expect(root.querySelector('[role="status"]')?.textContent).toBe("");
  const title = root.querySelector("h2");
  expect(title?.textContent).toBe(call.title);
  board.select(call.id);
  expect(root.querySelector("h2")).toBe(title);
  browser.document
    .querySelector("div button")
    ?.dispatchEvent(
      new browser.KeyboardEvent("keydown", { key: "Escape", bubbles: true }),
    );
  expect(root.ownerDocument.activeElement).toBe(
    root.querySelector("li:last-child button"),
  );
  expect(root.textContent).toContain("<i>Pack</i>");
  expect(root.querySelector("i")).toBeNull();
  expect(root.textContent).not.toContain("hidden");
  root.querySelector<HTMLButtonElement>("li button")?.click();
  expect(root.querySelector("h2")?.textContent).toBe("<i>Pack</i>");
  expect(root.ownerDocument.activeElement).toBe(root.querySelector("h2"));
  board.select("missing");
  expect(root.querySelectorAll("li")).toHaveLength(2);
  expect(calls).toHaveLength(0);
});

test("load needs no input, coalesces clicks and ignores late input and result", async () => {
  const { root, action, calls, initial, host } = await setup();
  expect(action.textContent).toBe("Load notes");
  expect(calls).toHaveLength(0);
  action.click();
  action.click();
  expect(root.textContent).toContain("Loading");
  await flush();
  expect(action.textContent).toBe("Refresh");
  expect(root.querySelector('[role="status"]')?.textContent).toBe(
    "Loaded 2 notes.",
  );
  const list = root.querySelector("ul");
  await initial(result(pack));
  await host.sendToolInput({ arguments: { account: "other" } });
  await flush();
  expect(root.querySelector("ul")).toBe(list);
  expect(root.textContent).toContain(call.title);
  expect(calls).toEqual([{ name: "list_notes", args: {} }]);
});

test("the original host result recovers a failed manual load without retrying", async () => {
  const { root, action, calls, host, reply } = await setup();
  await host.sendToolInput({ arguments: {} });
  reply(async () => ({ ...result(), isError: true }));
  action.click();
  await flush();
  const status = root.querySelector('[role="status"]');
  expect(status?.textContent).toBe("Could not load notes.");
  expect(action.textContent).toBe("Load notes");

  await host.sendToolResult(result(pack));
  await flush();
  expect(root.querySelector("li")?.textContent).toContain(pack.title);
  expect(status?.textContent).toBe("");
  expect(action.textContent).toBe("Refresh");
  expect(calls).toEqual([{ name: "list_notes", args: {} }]);
});

test("the host result wins a pending load and a removed selection stays cleared", async () => {
  const { root, board, reply, deferReply, action, initial, host } =
    await setup();
  const finish = deferReply();
  action.click();
  await flush();
  await initial(result(pack));
  expect(root.querySelector("li")?.textContent).toContain(pack.title);
  const status = root.querySelector('[role="status"]');
  expect(status?.textContent).toBe("Loaded 1 note.");
  board.select(pack.id);
  reply(async () => result());
  action.click();
  await flush();
  expect(status?.textContent).toBe("Refreshed. No notes yet.");
  finish(result(call));
  await host.sendToolResult(result(call));
  await flush();
  expect(root.textContent).toContain("No notes");
  reply(async () => result(pack));
  action.click();
  await flush();
  expect(status?.textContent).toBe("Refreshed 1 note.");
  expect(root.querySelector("li")?.textContent).toContain(pack.title);
});

test("a host result completing an explicit load announces an empty board once", async () => {
  const { root, action, deferReply, initial } = await setup();
  const finish = deferReply();
  action.click();
  await flush();
  await initial(result());
  finish(result(pack));
  await flush();
  expect(root.querySelector('[role="status"]')?.textContent).toBe(
    "Loaded. No notes yet.",
  );
  expect(root.querySelector("li")).toBeNull();
});

test("cancelling the original tool does not cancel a separate manual load", async () => {
  const { root, host, action, deferReply, board } = await setup();
  const finish = deferReply();
  board.select("missing");
  await host.sendToolInput({ arguments: {} });
  action.click();
  await host.sendToolCancelled({});
  await flush();
  expect(root.textContent).toContain("Loading notes");
  finish(result(call));
  await flush();
  expect(root.querySelector("li")?.textContent).toContain(call.title);
});

test("cancellation allows retry and transient failures keep the last good board", async () => {
  const { root, host, action, reply } = await setup();
  await host.sendToolInput({ arguments: {} });
  await host.sendToolCancelled({});
  await flush();
  expect(root.textContent).toContain("cancelled");
  action.click();
  await flush();
  expect(root.querySelectorAll("li")).toHaveLength(2);
  for (const failure of [
    async () => {
      throw new Error("denied");
    },
    async () => ({ ...result(), isError: true }),
    async () => result({ id: 1, title: "not a string id" }),
  ]) {
    reply(failure);
    action.click();
    await flush();
    expect(root.textContent).toContain("Showing previous notes");
    expect(root.querySelectorAll("li")).toHaveLength(2);
  }
});

test("the negotiated host controls refresh, theme and container bounds", async () => {
  const { root, host, action, calls, initial } = await setup(false);
  const board = root.querySelector("main");
  expect(board?.dataset.theme).toBe("dark");
  expect(action.hidden).toBe(true);
  await initial(result(pack));
  action.click();
  await host.sendHostContextChange({
    theme: "light",
    containerDimensions: { maxHeight: 128 },
  });
  await flush();
  expect(root.textContent).toContain("Ask in chat");
  expect(root.textContent).toContain(pack.title);
  expect(board?.dataset.theme).toBe("light");
  expect(board?.style.maxHeight).toBe("128px");
  expect(calls).toHaveLength(0);
});

test("server tools do not make a model-only launcher callable", async () => {
  const { root, action, calls, initial, host } = await setup();
  const launcher = (visibility: string[]) => ({
    tool: {
      name: "list_notes",
      inputSchema: { type: "object" as const },
      _meta: { ui: { visibility } },
    },
  });
  await host.sendHostContextChange({ toolInfo: launcher(["model"]) });
  await flush();
  expect(action.hidden).toBe(true);
  action.click();
  await initial(result(pack));
  action.click();
  await flush();
  expect(calls).toHaveLength(0);
  expect(root.textContent).toContain("Ask in chat");
  expect(root.textContent).toContain(pack.title);

  await host.sendHostContextChange({ toolInfo: launcher(["model", "app"]) });
  await flush();
  expect(action.hidden).toBe(false);
  action.click();
  await flush();
  expect(calls).toEqual([{ name: "list_notes", args: {} }]);
});

test("refresh follows the focused row by id and leaves outside focus alone", async () => {
  const { root, action, initial, deferReply } = await setup();
  await initial(result(pack, call));
  const finish = deferReply();
  action.click();
  root.querySelector<HTMLButtonElement>("li button")?.focus();
  finish(result(call, pack));
  await flush();
  expect(root.ownerDocument.activeElement).toBe(
    root.querySelector("li:last-child button"),
  );

  const outside = root.ownerDocument.createElement("button");
  root.append(outside);
  const next = deferReply();
  action.click();
  outside.focus();
  next(result(call));
  await flush();
  expect(root.querySelectorAll("li")).toHaveLength(1);
  expect(root.ownerDocument.activeElement).toBe(outside);
});

test("when the open note disappears, focus returns to Refresh", async () => {
  const { root, action, initial, deferReply } = await setup();
  await initial(result(pack));
  const finish = deferReply();
  action.click();
  root.querySelector<HTMLButtonElement>("li button")?.click();
  finish(result());
  await flush();
  expect(root.textContent).toContain("No notes yet.");
  expect(root.ownerDocument.activeElement).toBe(action);
});

test("connections isolate identical IDs and disposal ignores late callbacks", async () => {
  const a = await setup();
  const b = await setup();
  a.board.select(pack.id);
  await a.initial(result(pack));
  await b.initial(result({ id: pack.id, title: "Book train" }));
  expect(a.root.querySelector("h2")?.textContent).toBe(pack.title);
  expect(b.root.querySelector("li")?.textContent).toContain("Book train");
  a.action.click();
  a.board.dispose();
  a.board.select(null);
  a.board.connected();
  await a.host.sendToolResult(result(call));
  await flush();
  expect(a.root.childElementCount).toBe(0);
  expect(b.root.textContent).not.toContain(pack.title);
});
