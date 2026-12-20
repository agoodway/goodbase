import { expect, test } from "bun:test";
import { App } from "@modelcontextprotocol/ext-apps";
import { InMemoryTransport } from "@modelcontextprotocol/sdk/inMemory.js";
import type { Tool } from "@modelcontextprotocol/sdk/types.js";
import { tool, uri } from "../view.json";
import { previewBridge } from "./bridge";
import { policy } from "./policy";
import { authenticated, callFromApp, openView } from "./source";

const launch: Tool = {
  name: tool,
  inputSchema: { type: "object" },
  _meta: { ui: { resourceUri: uri } },
};
const result = {
  content: [],
  structuredContent: { notes: [] },
  _meta: { view: "only" },
};

test("one complete input and result after initialization, teardown before disconnect", async () => {
  const [host, frame] = InMemoryTransport.createLinkedPair();
  const events: unknown[] = [];
  const view = {
    tool: launch,
    modelTools: [tool],
    appTools: [tool],
    html: "",
    csp: undefined,
    result,
  };
  const { bridge, close } = previewBridge(view, "light", async () => result);
  const app = new App(
    { name: "Test", version: "1" },
    {},
    { autoResize: false },
  );
  bridge.addEventListener("initialized", () => events.push("initialized"));
  app.ontoolinput = (input) => events.push(input);
  app.ontoolresult = (value) => events.push(value);
  app.onteardown = () => {
    events.push("teardown");
    return {};
  };
  app.onclose = () => events.push("disconnected");
  await bridge.connect(host);
  await app.connect(frame);
  await frame.send({ jsonrpc: "2.0", method: "ui/notifications/initialized" });
  await expect(
    app.callServerTool({ name: tool, arguments: { account: "other" } }),
  ).rejects.toThrow();
  await expect(app.callServerTool({ name: `${tool}_model` })).rejects.toThrow(
    "Tool unavailable",
  );
  await close();
  await close();
  expect(events).toEqual([
    "initialized",
    { arguments: {} },
    result,
    "initialized",
    "teardown",
    "disconnected",
  ]);
});

test("the sandbox only loads declared origins for each resource type", () => {
  expect(policy()).toContain("connect-src 'none'");
  expect(policy()).toContain("frame-src 'none'");
  const csp = policy({
    connectDomains: ["https://api.example.org"],
    resourceDomains: ["https://cdn.example.org"],
  });
  expect(csp).toContain("connect-src https://api.example.org;");
  expect(csp).toContain("img-src data: https://cdn.example.org;");
  expect(() =>
    policy({ frameDomains: ["https://example.org; connect-src *"] }),
  ).toThrow();
});

type Intercept = (
  method: string,
  session: string | null,
) => Promise<Response | void>;

function legacyEndpoint(intercept?: Intercept) {
  const token = crypto.randomUUID();
  const calls: unknown[] = [];
  const helper = {
    ...launch,
    name: `${tool}_helper`,
    _meta: { ui: { visibility: ["app"] } },
  };
  const model = {
    ...launch,
    name: `${tool}_model`,
    _meta: { ui: { visibility: ["model"], resourceUri: uri } },
  };
  const state = { allowed: true, deleted: [] as string[], sessions: 0 };
  const csp = { connectDomains: ["https://api.example.org"] };
  const server = Bun.serve({
    hostname: "127.0.0.1",
    port: 0,
    async fetch(request) {
      if (request.headers.get("authorization") !== `Bearer ${token}`)
        return new Response(null, { status: 401 });
      if (request.method === "GET") return new Response(null, { status: 405 });
      const session = request.headers.get("mcp-session-id");
      if (request.method === "DELETE") {
        if (session) state.deleted.push(session);
        return new Response(null, { status: 204 });
      }
      const { id, method, params } = await request.json();
      const failure = await intercept?.(method, session);
      if (failure) return failure;
      const reply = (value: unknown) =>
        Response.json(
          { jsonrpc: "2.0", id, result: value },
          { headers: { "Mcp-Session-Id": String(state.sessions) } },
        );
      if (method === "initialize") {
        if (session !== null) return new Response(null, { status: 400 });
        state.sessions++;
        calls.push(params.capabilities.extensions, params.protocolVersion);
        return reply({
          protocolVersion: "2025-11-25",
          serverInfo: { name: "Test", version: "1" },
          capabilities: { tools: {}, resources: {} },
        });
      }
      if (session !== String(state.sessions))
        return new Response(null, { status: 400 });
      if (method === "notifications/initialized")
        return new Response(null, { status: 202 });
      if (method === "tools/list")
        return reply(
          params.cursor === "next"
            ? { tools: [launch] }
            : {
                tools: state.allowed ? [model, helper] : [model],
                nextCursor: "next",
              },
        );
      if (method === "resources/read" && params.uri === uri) {
        return reply({
          contents: [
            {
              uri,
              mimeType: "text/html;profile=mcp-app",
              text: "<main></main>",
              _meta: { ui: { csp } },
            },
          ],
        });
      }
      if (method === "tools/call") {
        calls.push(params.name);
        return reply(result);
      }
      return new Response(null, { status: 400 });
    },
  });
  return { server, token, calls, state, model, helper, csp };
}

async function legacyServer(intercept?: Intercept) {
  const { server, ...fixture } = legacyEndpoint(intercept);
  try {
    const source = await authenticated(server.url.href, fixture.token);
    return {
      source,
      ...fixture,
      async [Symbol.asyncDispose]() {
        try {
          await source.close();
        } finally {
          await server.stop(true);
        }
      },
    };
  } catch (error) {
    await server.stop(true);
    throw error;
  }
}

test("authenticated preview keeps open and call alive across paged discovery", async () => {
  const fixture = legacyEndpoint(async (method) => {
    // Opt into a real 23.5s POST without making routine checks wait on Bun's idle timer.
    if (Bun.env.MCP_PREVIEW_SLOW === "1") {
      if (method === "tools/list") await Bun.sleep(8000);
      if (method === "tools/call") await Bun.sleep(7500);
    }
  });
  using server = fixture.server;
  await using preview = Bun.spawn(
    [process.execPath, "preview/index.ts", "--endpoint", server.url.href],
    { env: { ...Bun.env, MCP_TOKEN: fixture.token }, stdout: "pipe" },
  );
  const { value } = await preview.stdout.getReader().read();
  const line = new TextDecoder().decode(value);
  const { origin } = new URL(line.replace(/^MCP Apps preview: /, ""));
  async function post(path: string, body?: string) {
    const response = await fetch(origin + path, {
      method: "POST",
      headers: { origin },
      body,
    });
    expect(response.status).toBe(200);
    return response.json();
  }
  const [view, call] = await Promise.all([post("/open"), post("/call", tool)]);
  expect(view.result).toEqual(result);
  expect(call).toEqual(result);
  preview.kill();
  await preview.exited;
  expect(fixture.state.deleted).toEqual(["1"]);
}, 35_000);

test("the legacy SDK client pages, rechecks visibility and keeps its bearer out of the view", async () => {
  await using fixture = await legacyServer();
  const { source, calls, state, model, helper, csp } = fixture;
  const view = await openView(source);
  expect(view.modelTools).toEqual([model.name, tool]);
  expect(view.appTools).toEqual([helper.name, tool]);
  expect(view.csp).toEqual(csp);
  expect(JSON.stringify(view)).not.toContain(fixture.token);
  await expect(callFromApp(source, model.name)).rejects.toThrow();
  await callFromApp(source, helper.name);
  state.allowed = false;
  await expect(callFromApp(source, helper.name)).rejects.toThrow();
  await callFromApp(source, tool);
  expect(calls).toEqual([
    {
      "io.modelcontextprotocol/ui": {
        mimeTypes: ["text/html;profile=mcp-app"],
      },
    },
    "2025-11-25",
    tool,
    helper.name,
    tool,
  ]);
  await source.close();
  expect(state.deleted).toEqual(["1"]);
});

test("two expired discoveries share one new session and only call on that session", async () => {
  const both = Promise.withResolvers<void>();
  const invoked: string[] = [];
  let stale = 0;
  await using fixture = await legacyServer(async (method, session) => {
    if (method === "tools/list" && session === "1") {
      if (++stale === 2) both.resolve();
      await both.promise;
      return new Response(null, { status: 404 });
    }
    if (method === "tools/call" && session) invoked.push(session);
  });
  const { source, state } = fixture;
  await Promise.all([openView(source), callFromApp(source, tool)]);
  expect(state.sessions).toBe(2);
  expect(invoked).toEqual(["2", "2"]);
  await Promise.all([source.close(), source.close()]);
  await expect(openView(source)).rejects.toThrow("Preview closed");
  expect(state.deleted).toEqual(["2"]);
});

test("a persistent 404 retries discovery from page one only once", async () => {
  const requests: string[] = [];
  await using fixture = await legacyServer(async (method, session) => {
    if (session && method !== "notifications/initialized")
      requests.push(`${session}:${method}`);
    if (method === "resources/read") return new Response(null, { status: 404 });
  });
  await expect(openView(fixture.source)).rejects.toThrow(
    "Streamable HTTP error",
  );
  expect(fixture.state.sessions).toBe(2);
  expect(requests).toEqual([
    "1:tools/list",
    "1:tools/list",
    "1:resources/read",
    "2:tools/list",
    "2:tools/list",
    "2:resources/read",
  ]);
});

function capacityExceeded() {
  return Response.json(
    {
      jsonrpc: "2.0",
      id: 3,
      error: {
        code: -32600,
        message: "Request ID tracking capacity exceeded",
        data: { type: "request_id_capacity_exceeded" },
      },
    },
    { status: 429, headers: { "Retry-After": "1" } },
  );
}

test("an exhausted session restarts discovery once and releases the old request IDs", async () => {
  const requests: string[] = [];
  await using fixture = await legacyServer(async (method, session) => {
    if (session && method !== "notifications/initialized")
      requests.push(`${session}:${method}`);
    if (method === "resources/read" && session === "1")
      return capacityExceeded();
  });
  expect((await openView(fixture.source)).result).toEqual(result);
  expect(fixture.state.deleted).toEqual(["1"]);
  expect(requests).toEqual([
    "1:tools/list",
    "1:tools/list",
    "1:resources/read",
    "2:tools/list",
    "2:tools/list",
    "2:resources/read",
    "2:tools/call",
  ]);
});

test("persistent request ID exhaustion stops after the replacement session", async () => {
  await using fixture = await legacyServer(async (method) => {
    if (method === "tools/list") return capacityExceeded();
  });
  await expect(callFromApp(fixture.source, tool)).rejects.toThrow("capacity");
  expect(fixture.state.sessions).toBe(2);
  expect(fixture.state.deleted).toEqual(["1", "2"]);
});

test("ordinary throttling does not retry or discard the session", async () => {
  let lists = 0;
  await using fixture = await legacyServer(async (method) => {
    if (method !== "tools/list") return;
    if (++lists === 1)
      return new Response("Too many requests", { status: 429 });
    if (lists === 2)
      return Response.json(
        {
          error: {
            message: "request_id_capacity_exceeded",
            data: { type: "rate_limit_exceeded" },
          },
        },
        { status: 429 },
      );
  });
  for (const expected of [1, 2]) {
    await expect(openView(fixture.source)).rejects.toThrow(
      "Streamable HTTP error",
    );
    expect(lists).toBe(expected);
  }
  expect((await openView(fixture.source)).result).toEqual(result);
  expect(fixture.state.sessions).toBe(1);
});

test.each([404, 429])(
  "a lost tool response (%i) never repeats the invocation",
  async (status) => {
    let calls = 0;
    await using fixture = await legacyServer(async (method) => {
      if (method === "tools/call" && ++calls === 1)
        return status === 429
          ? capacityExceeded()
          : new Response(null, { status });
    });
    await expect(callFromApp(fixture.source, tool)).rejects.toThrow(
      "Streamable HTTP error",
    );
    expect(calls).toBe(1);
    expect(fixture.state.sessions).toBe(1);
    await callFromApp(fixture.source, tool);
    expect(calls).toBe(2);
    expect(fixture.state.sessions).toBe(2);
  },
);

test("a failed handshake does not poison the next explicit reload", async () => {
  let attempts = 0;
  await using fixture = await legacyServer(async (method, session) => {
    if (method === "initialize" && ++attempts === 2)
      return new Response(null, { status: 503 });
    if (method === "tools/list" && session === "1")
      return new Response(null, { status: 404 });
  });
  await expect(openView(fixture.source)).rejects.toThrow(
    "Streamable HTTP error",
  );
  expect(attempts).toBe(2);
  expect((await openView(fixture.source)).result).toEqual(result);
  expect(attempts).toBe(3);
});

test("closing during reinitialization prevents further discovery", async () => {
  const started = Promise.withResolvers<void>();
  const release = Promise.withResolvers<void>();
  let attempts = 0;
  await using fixture = await legacyServer(async (method) => {
    if (method === "initialize" && ++attempts === 2) {
      started.resolve();
      await release.promise;
    }
    if (method === "tools/list") return new Response(null, { status: 404 });
  });
  const pending = Promise.allSettled([openView(fixture.source)]);
  await started.promise;
  await fixture.source.close();
  release.resolve();
  expect((await pending)[0].status).toBe("rejected");
  await expect(openView(fixture.source)).rejects.toThrow("Preview closed");
  expect(attempts).toBe(2);
});
