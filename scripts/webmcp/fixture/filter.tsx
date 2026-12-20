import {
  WebMCPProvider,
  useWebMCPTool,
  useWebMCPWrite,
} from "@agoodway/goodbase-webmcp-react";
import { StrictMode, useState } from "react";
import { createRoot } from "react-dom/client";

function Directory() {
  const [query, setQuery] = useState("");
  useWebMCPTool({
    name: "demo.filter",
    description: "Filter visible names",
    inputSchema: {
      type: "object",
      properties: { q: { type: "string" } },
      required: ["q"],
      additionalProperties: false,
    },
    async execute({ q }) {
      if (typeof q !== "string") return { ok: false, error: "invalid" };
      setQuery(q);
      return { ok: true, data: {} };
    },
  });
  useWebMCPWrite({
    name: "demo.save",
    description: "Save the filter",
    account: "Example account",
    inputSchema: {
      type: "object",
      properties: { q: { type: "string" } },
      required: ["q"],
      additionalProperties: false,
    },
    async submit({ q }, _signal, key) {
      if (typeof q !== "string") return { ok: false, error: "invalid" };
      localStorage.setItem("demo.saved", JSON.stringify({ q, key }));
      return { ok: true, data: {} };
    },
  });
  return (
    <ul id="react-names">
      {["Ada", "Grace"]
        .filter((name) => name.includes(query))
        .map((name) => (
          <li key={name}>{name}</li>
        ))}
    </ul>
  );
}
const root = createRoot(
  document.body.appendChild(document.createElement("main")),
);
root.render(
  <StrictMode>
    <WebMCPProvider scopeKey="demo">
      <Directory />
    </WebMCPProvider>
  </StrictMode>,
);
window.addEventListener("pagehide", () => root.unmount());
