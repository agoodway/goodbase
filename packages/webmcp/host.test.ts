import { expect, test } from "bun:test";
import type { Tool } from "./src/index";
import { browserHost, createRegistry } from "./src/index.mjs";

function withWindow(value: unknown, run: () => Promise<void>) {
  const descriptor = Object.getOwnPropertyDescriptor(globalThis, "window");
  Object.defineProperty(globalThis, "window", { configurable: true, value });
  return run().finally(() => {
    if (descriptor) Object.defineProperty(globalThis, "window", descriptor);
    else Reflect.deleteProperty(globalThis, "window");
  });
}

const tool: Tool = {
  name: "demo.search",
  description: "Search",
  inputSchema: { type: "object" },
  async execute(input, signal) {
    return { ok: true, data: { input, aborted: signal.aborted } };
  },
};
test("inert during SSR and on unsupported browsers", async () => {
  for (const value of [undefined, {}, { toolManager: {} }]) {
    await withWindow(value, async () => {
      const host = browserHost();
      expect(host).toBeNull();
      const release = await createRegistry(host).child().add(tool);
      release();
    });
  }
});
test("register the native descriptor and forward execution options", async () => {
  const registrations: unknown[][] = [];
  const toolManager = {
    registerTool(...args: unknown[]) {
      expect(this).toBe(toolManager);
      registrations.push(args);
    },
  };
  await withWindow({ toolManager }, async () => {
    const controller = new AbortController();
    await browserHost()?.register(tool, controller.signal);
    expect(registrations).toEqual([
      [
        {
          name: tool.name,
          naturalLanguageProperties: {
            description: tool.description,
            inputSchema: tool.inputSchema,
            outputSchema: {
              type: "object",
              properties: {
                ok: { type: "boolean" },
                data: { type: "object" },
                error: { type: "string" },
              },
              required: ["ok"],
            },
          },
          execute: expect.any(Function),
        },
        { signal: controller.signal },
      ],
    ]);
    const native = registrations[0]?.[0] as {
      execute: (
        input: object,
        options: { signal: AbortSignal },
      ) => Promise<unknown>;
    };
    const input = { q: "Ada" };
    const caller = new AbortController();
    caller.abort();
    expect(await native.execute(input, { signal: caller.signal })).toEqual({
      ok: true,
      data: { input, aborted: true },
    });
  });
});

test("native rejection reaches the registry", async () => {
  const toolManager = {
    async registerTool() {
      throw Error("registration rejected");
    },
  };
  await withWindow({ toolManager }, async () => {
    await expect(
      browserHost()?.register(tool, new AbortController().signal),
    ).rejects.toThrow("registration rejected");
  });
});
