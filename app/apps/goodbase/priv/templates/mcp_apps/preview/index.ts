import { parseArgs } from "node:util";
import { McpUiResourceCspSchema } from "@modelcontextprotocol/ext-apps/app-bridge";
import { policy } from "./policy";
import { authenticated, callFromApp, fixtures, openView } from "./source";

const {
  values: { endpoint, fixture, port },
} = parseArgs({
  options: {
    endpoint: { type: "string" },
    fixture: { type: "string" },
    port: { type: "string", default: "0" },
  },
});
if (endpoint && fixture)
  throw new Error("Choose either --endpoint or --fixture.");

const build = await Bun.build({
  entrypoints: ["./preview/browser.ts"],
  target: "browser",
});
const [script] = build.outputs;
if (!build.success || !script)
  throw new AggregateError(build.logs, "Preview build failed");
const source = endpoint
  ? await authenticated(endpoint, Bun.env.MCP_TOKEN)
  : await fixtures(fixture);
const hostname = "127.0.0.1";
const noStore = { "Cache-Control": "no-store" };
const denied = () => new Response("Preview unavailable", { status: 403 });

// The proxy has its own origin. Its response CSP also applies to the srcdoc view.
const sandbox = Bun.serve({
  hostname,
  port: 0,
  development: false,
  fetch(request, server): Response {
    if (request.headers.get("host") !== server.url.host) return denied();
    const url = new URL(request.url);
    if (url.pathname === "/sandbox.js")
      return new Response(Bun.file("preview/sandbox.js"));
    const csp = McpUiResourceCspSchema.parse(
      JSON.parse(url.searchParams.get("csp") ?? "{}"),
    );
    return new Response(Bun.file("preview/sandbox.html"), {
      headers: {
        ...noStore,
        "Content-Security-Policy": `${policy(csp)}; frame-ancestors ${host.url.origin}`,
        "Referrer-Policy": "no-referrer",
      },
    });
  },
  error: denied,
});

const host = Bun.serve({
  hostname,
  port: Number(port),
  development: false,
  async fetch(request, server) {
    if (request.headers.get("host") !== server.url.host) return denied();
    const path = new URL(request.url).pathname;
    if (path === "/") {
      return new Response(Bun.file("preview/index.html"), {
        headers: {
          ...noStore,
          "Content-Security-Policy": `default-src 'none'; script-src 'self'; style-src 'unsafe-inline'; connect-src 'self'; frame-src ${sandbox.url.origin}; frame-ancestors 'none'; base-uri 'none'`,
        },
      });
    }
    if (path === "/browser.js")
      return new Response(script, { headers: noStore });
    if (
      request.method !== "POST" ||
      request.headers.get("origin") !== server.url.origin
    )
      return denied();
    // A single POST can span many pages, each with its own SDK deadline.
    if (path === "/open") {
      if (endpoint) server.timeout(request, 0);
      const view = await openView(source);
      const proxy = new URL(sandbox.url);
      proxy.searchParams.set("csp", JSON.stringify(view.csp ?? {}));
      return Response.json(
        { ...view, proxy, mode: endpoint ? "Authenticated" : "Fixture" },
        { headers: noStore },
      );
    }
    if (path === "/call") {
      const name = await request.text();
      if (endpoint) server.timeout(request, 0);
      return Response.json(await callFromApp(source, name), {
        headers: noStore,
      });
    }
    return denied();
  },
  error: denied,
});

async function stop() {
  await Promise.all([host.stop(true), sandbox.stop(true)]);
  if ("close" in source) await source.close();
}
process.once("SIGINT", stop);
process.once("SIGTERM", stop);
console.log(`MCP Apps preview: ${host.url}`);
