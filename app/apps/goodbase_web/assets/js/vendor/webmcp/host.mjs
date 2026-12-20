/** @returns {import("./index").Host | null} */
export function browserHost() {
  const manager = globalThis.window?.toolManager;
  if (typeof manager?.registerTool !== "function") return null;
  return {
    async register(tool, signal) {
      await manager.registerTool(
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
          execute: (input, options) => tool.execute(input, options.signal),
        },
        { signal },
      );
    },
  };
}
