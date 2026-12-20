export function webMCPHooks(createOwner) {
  function mount() {
    const rows = this.el.querySelectorAll("li");
    this.owner = createOwner();
    void this.owner.add({
      name: "demo.filter",
      description: "Filter visible names. Use an empty query to reset.",
      inputSchema: {
        type: "object",
        properties: { q: { type: "string" } },
        required: ["q"],
        additionalProperties: false,
      },
      async execute({ q }) {
        if (typeof q !== "string") return { ok: false, error: "invalid" };
        for (const row of rows) row.hidden = !row.textContent.includes(q);
        return { ok: true, data: {} };
      },
    });
  }
  function dispose() {
    this.owner.dispose();
  }
  return {
    DirectoryFilter: {
      mounted: mount,
      disconnected: dispose,
      reconnected: mount,
      destroyed: dispose,
    },
  };
}
