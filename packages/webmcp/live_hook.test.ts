import { expect, jest, test } from "bun:test";
import v from "../../app/apps/goodbase/test/fixtures/webmcp/v1.json";
import { createWebMCPHook } from "../../app/apps/goodbase_web/assets/js/web_mcp.mjs";
import type { Owner, Tool } from "./src/index";

function mount(available = true) {
  const active = new Set<Tool>();
  const events: { event: string; input: unknown }[] = [];
  const replies: ((reply: unknown) => void)[] = [];
  let additions = 0;
  function owner(): Owner {
    const tools = new Set<Tool>();
    return {
      child: owner,
      async add(tool) {
        additions++;
        tools.add(tool);
        active.add(tool);
        return () => active.delete(tool);
      },
      dispose() {
        for (const tool of tools) active.delete(tool);
      },
    };
  }
  const hook = {
    ...createWebMCPHook(owner(), available),
    el: { id: "demo", dataset: { webmcpKey: "first" } },
    pushEvent(event: string, input: unknown) {
      events.push({ event, input });
      return new Promise((resolve) => replies.push(resolve));
    },
  };
  hook.mounted();
  return {
    hook,
    events,
    active,
    additions: () => additions,
    async reply(index: number, value: unknown) {
      replies[index]?.(value);
      await new Promise<void>((resolve) => setImmediate(resolve));
    },
    current() {
      expect(active.size).toBe(1);
      const [tool] = active;
      if (!tool) throw new Error("Missing tool");
      return tool;
    },
  };
}

test("only key changes replace the view's tools before rediscovery", async () => {
  const { hook, events, active, current, reply } = mount();
  const { event, input } = v.list;
  expect(events).toEqual([{ event, input }]);
  await reply(0, v.list.reply);
  const tool = current();
  expect(tool).toMatchObject(v.list.reply.tools[0] ?? {});
  hook.updated();
  expect(current()).toBe(tool);
  hook.el.dataset.webmcpKey = "second";
  hook.updated();
  expect(active.size).toBe(0);
  expect(events).toEqual([
    { event, input },
    { event, input },
  ]);
  await reply(1, v.list.reply);
  const call = current().execute(
    v.call.input.args,
    new AbortController().signal,
  );
  expect(events[2]).toEqual({ event: v.call.event, input: v.call.input });
  await reply(2, v.call.reply);
  expect<unknown>(await call).toEqual(v.call.reply);
  hook.destroyed();
  expect(active.size).toBe(0);
});

test("disconnect cancels immediately and a late reply cannot reach the new view", async () => {
  const { hook, events, active, current, reply } = mount();
  await reply(0, v.list.reply);
  const tool = current();
  const oldCall = tool.execute(v.call.input.args, new AbortController().signal);
  hook.disconnected();
  expect(active.size).toBe(0);
  hook.updated();
  expect(events).toHaveLength(2);
  expect(await oldCall).toEqual({ ok: false, error: "cancelled" });
  hook.reconnected();
  await reply(2, v.list.reply);
  await reply(1, v.call.reply);
  expect(await oldCall).toEqual({ ok: false, error: "cancelled" });
  expect(current()).not.toBe(tool);
  expect(events).toHaveLength(3);
  hook.destroyed();
});

test("late discovery cannot publish after replacement or destruction", async () => {
  const { hook, additions, reply } = mount();
  hook.el.dataset.webmcpKey = "other";
  hook.updated();
  await reply(0, v.list.reply);
  hook.destroyed();
  await reply(1, v.list.reply);
  expect(additions()).toBe(0);
});

test("unsupported hosts stay inert through reconnect", () => {
  const { hook, events } = mount(false);
  hook.updated();
  hook.disconnected();
  hook.reconnected();
  hook.destroyed();
  expect(events).toEqual([]);
});

test("caller abort and timeout settle without retries", async () => {
  const { hook, current, reply, events } = mount();
  await reply(0, v.list.reply);
  jest.useFakeTimers();
  try {
    const controller = new AbortController();
    const aborted = current().execute({}, controller.signal);
    controller.abort();
    expect(await aborted).toEqual({ ok: false, error: "cancelled" });
    const pending = current().execute({}, new AbortController().signal);
    jest.advanceTimersByTime(30000);
    expect(await pending).toEqual({ ok: false, error: "unavailable" });
    expect(events).toHaveLength(3);
    hook.destroyed();
  } finally {
    jest.useRealTimers();
  }
});

test("removing a scope key suspends discovery until the key returns", async () => {
  const { hook, current, active, reply, events } = mount();
  await reply(0, v.list.reply);
  const previous = current();
  hook.el.dataset.webmcpKey = "";
  hook.updated();
  expect(active.size).toBe(0);
  expect(events).toHaveLength(1);
  hook.el.dataset.webmcpKey = "restored";
  hook.updated();
  await reply(1, v.list.reply);
  expect(current()).not.toBe(previous);
  hook.destroyed();
});
