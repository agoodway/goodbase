import { afterEach, beforeEach, expect, test } from "bun:test";
import type { Host, Tool } from "@agoodway/goodbase-webmcp";
import { Window } from "happy-dom";
import { StrictMode, act } from "react";
import { type Root, createRoot } from "react-dom/client";
import { renderToString } from "react-dom/server";
import { WebMCPProvider, useWebMCPTool, useWebMCPWrite } from "./index";

let browser: Window;
let root: Root;
const original = {
  window: globalThis.window,
  document: globalThis.document,
  IS_REACT_ACT_ENVIRONMENT: Reflect.get(globalThis, "IS_REACT_ACT_ENVIRONMENT"),
};
beforeEach(() => {
  browser = new Window();
  Object.assign(globalThis, {
    window: browser,
    document: browser.document,
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  root = createRoot(document.body.appendChild(document.createElement("div")));
});
afterEach(async () => {
  await act(async () => root.unmount());
  Object.assign(globalThis, original);
  await browser.close();
});

function recorder(pending?: Promise<void>) {
  const registrations: { tool: Tool; signal: AbortSignal }[] = [];
  const host: Host = {
    async register(tool, signal) {
      registrations.push({ tool, signal });
      await pending;
    },
  };
  return {
    host,
    registrations,
    active: () => registrations.filter((r) => !r.signal.aborted),
  };
}

function Action({
  run,
  name = "demo.filter",
}: { run: () => void; name?: string }) {
  useWebMCPTool({
    name,
    description: "Filter rows",
    inputSchema: { type: "object" },
    async execute() {
      run();
      return { ok: true, data: {} };
    },
  });
  return <span>Demo</span>;
}

test("Strict Mode keeps just the latest committed callback without replacing an unchanged tool", async () => {
  const { host, active, registrations } = recorder();
  const calls: string[] = [];
  const render = (label: string, selection = "row1", scope = "member") =>
    act(async () =>
      root.render(
        <StrictMode>
          <WebMCPProvider host={host} scopeKey={scope}>
            <WebMCPProvider scopeKey={selection}>
              <Action run={() => calls.push(label)} />
            </WebMCPProvider>
          </WebMCPProvider>
        </StrictMode>,
      ),
    );
  await render("old");
  expect(active()).toHaveLength(1);
  const first = active()[0];
  if (!first) throw new Error("Missing registration");
  const count = registrations.length;
  await render("new");
  expect(registrations).toHaveLength(count);
  await first.tool.execute({}, new AbortController().signal);
  expect(calls).toEqual(["new"]);
  await render("selected", "row2");
  expect(first.signal.aborted).toBe(true);
  expect(active()).toHaveLength(1);
  const selected = active()[0];
  if (!selected) throw new Error("Missing selection");
  await render("updated", "row2", "owner");
  expect(selected.signal.aborted).toBe(true);
  expect(active()).toHaveLength(1);
});

test("sibling providers share names while pending registration is cancelled on unmount", async () => {
  let resolve!: () => void;
  const { host, active } = recorder(
    new Promise<void>((r) => {
      resolve = r;
    }),
  );
  await act(async () =>
    root.render(
      ["one", "two"].map((scope) => (
        <WebMCPProvider key={scope} scopeKey={scope} host={host}>
          <Action run={() => {}} />
        </WebMCPProvider>
      )),
    ),
  );
  expect(active()).toHaveLength(1);
  await act(async () => root.render(null));
  expect(active()).toHaveLength(0);
  resolve();
});

test("server rendering and unsupported browsers leave the UI alone", async () => {
  const { host, registrations } = recorder();
  const action = <Action run={() => {}} />;
  expect(
    renderToString(
      <WebMCPProvider scopeKey="a" host={host}>
        {action}
      </WebMCPProvider>,
    ),
  ).toBe("<span>Demo</span>");
  expect(registrations).toHaveLength(0);
  await act(async () =>
    root.render(<WebMCPProvider scopeKey="a">{action}</WebMCPProvider>),
  );
  expect(document.body.textContent).toBe("Demo");
});

test("null and conflicting hosts cannot publish through siblings or ancestors", async () => {
  const primary = recorder();
  const other = recorder();
  await act(async () =>
    root.render(
      <>
        <WebMCPProvider scopeKey="account" host={primary.host}>
          <Action name="active" run={() => {}} />
          <WebMCPProvider scopeKey="disabled" host={null}>
            <Action name="nested-disabled" run={() => {}} />
          </WebMCPProvider>
          <WebMCPProvider scopeKey="conflict" host={other.host}>
            <Action name="nested-conflict" run={() => {}} />
          </WebMCPProvider>
        </WebMCPProvider>
        <WebMCPProvider scopeKey="disabled" host={null}>
          <Action name="disabled" run={() => {}} />
        </WebMCPProvider>
        <WebMCPProvider scopeKey="conflict" host={other.host}>
          <Action name="conflict" run={() => {}} />
        </WebMCPProvider>
      </>,
    ),
  );
  expect(primary.registrations.map((r) => r.tool.name)).toEqual(["active"]);
  expect(other.registrations).toHaveLength(0);
});

test("writes require review of the exact account and values, and never retry", async () => {
  const { host, active } = recorder();
  const submissions: string[] = [];
  function Settings() {
    useWebMCPWrite({
      name: "demo.save",
      description: "Save label",
      account: "Acme",
      inputSchema: { type: "object" },
      async submit({ label }, signal, key) {
        expect(signal.aborted).toBe(false);
        expect(label).toBe("Ada");
        submissions.push(key);
        return { ok: true, data: {} };
      },
    });
    return null;
  }
  await act(async () =>
    root.render(
      <WebMCPProvider host={host} scopeKey="alice/acme">
        <Settings />
      </WebMCPProvider>,
    ),
  );
  const tool = active()[0]?.tool;
  if (!tool) throw Error("Write tool missing");
  const input = { label: "Ada" };
  const run = () => tool.execute(input, new AbortController().signal);
  window.confirm = () => false;
  expect(await run()).toEqual({ ok: false, error: "cancelled" });
  expect(submissions).toEqual([]);
  let preview = "";
  window.confirm = (message) => {
    preview = String(message);
    input.label = "Mallory";
    return true;
  };
  expect((await run()).ok).toBe(true);
  expect(preview).toContain("Acme");
  expect(preview).toContain("Ada");
  expect(preview).toContain("Save label");
  expect(submissions).toHaveLength(1);
  expect(submissions[0]).toMatch(/^[a-f0-9-]{36}$/);
});
