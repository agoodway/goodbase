import { expect, spyOn, test } from "bun:test";
import type { Result, Tool } from "./src/index";
import { createRegistry } from "./src/index.mjs";

const tool: Tool = {
  name: "demo.search",
  description: "Search",
  inputSchema: { type: "object" },
  async execute() {
    return { ok: true, data: {} };
  },
};
function recording() {
  const entries: { tool: Tool; signal: AbortSignal }[] = [];
  const register = async (tool: Tool, signal: AbortSignal) => {
    entries.push({ tool, signal });
  };
  const activeNames = () =>
    entries.filter((x) => !x.signal.aborted).map((x) => x.tool.name);
  return { register, entries, activeNames };
}
test("a deferred registration and stale disposer cannot remove a successor", async () => {
  const { register, entries, activeNames } = recording();
  let resolve = () => {};
  const pending = new Promise<void>((done) => {
    resolve = done;
  });
  const registry = createRegistry({
    async register(tool, signal) {
      await register(tool, signal);
      if (signal === entries[0]?.signal) await pending;
    },
  });
  const old = registry.child();
  const registration = old.child().add(tool);
  old.dispose();
  await old.child().add(tool);
  await registry.child().add(tool);
  resolve();
  const release = await registration;
  release();
  release();
  expect(entries).toHaveLength(2);
  expect(entries[0]?.signal.aborted).toBe(true);
  expect(activeNames()).toEqual(["demo.search"]);
  registry.dispose();
  expect(activeNames()).toEqual([]);
});
test("reserve before awaiting and release rejected registrations for retry", async () => {
  const warn = spyOn(console, "warn").mockImplementation(() => {});
  try {
    const host = recording();
    const registry = createRegistry({
      async register(tool, signal) {
        await host.register(tool, signal);
        if (host.entries.length === 1) throw Error("secret");
      },
    });
    const first = registry.add(tool);
    const duplicate = registry.child().add(tool);
    await Promise.all([first, duplicate]);
    expect(host.entries).toHaveLength(1);
    expect(host.activeNames()).toEqual([]);
    const release = await registry.add(tool);
    const rejected = await registry.add(tool);
    rejected();
    expect(host.activeNames()).toEqual(["demo.search"]);
    expect(warn.mock.calls).toHaveLength(3);
    expect(JSON.stringify(warn.mock.calls)).not.toContain("secret");
    release();
    expect(host.activeNames()).toEqual([]);
  } finally {
    warn.mockRestore();
  }
});
for (const cause of ["owner", "caller"]) {
  test(`cancel on ${cause} abort even if the handler ignores it`, async () => {
    const host = recording();
    const registry = createRegistry(host);
    let finish: (result: Result) => void = () => {};
    const signals: AbortSignal[] = [];
    await registry.add({
      ...tool,
      execute(_, signal) {
        signals.push(signal);
        return new Promise<Result>((done) => {
          finish = done;
        });
      },
    });
    const caller = new AbortController();
    const invoke = () => host.entries[0]?.tool.execute({}, caller.signal);
    const reply = invoke();
    if (cause === "owner") registry.dispose();
    else caller.abort();
    expect(await reply).toEqual({ ok: false, error: "cancelled" });
    expect(signals[0]?.aborted).toBe(true);
    finish({ ok: true, data: {} });
    expect(await invoke()).toEqual({ ok: false, error: "cancelled" });
    expect(signals).toHaveLength(1);
  });
}
test("execution exceptions stay private", async () => {
  const host = recording();
  await createRegistry(host).add({
    ...tool,
    async execute() {
      throw Error("secret");
    },
  });
  expect(
    await host.entries[0]?.tool.execute({}, new AbortController().signal),
  ).toEqual({ ok: false, error: "failed" });
});
