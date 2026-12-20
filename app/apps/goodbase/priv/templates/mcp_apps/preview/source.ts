import {
  McpUiResourceCspSchema,
  McpUiToolMetaSchema,
  RESOURCE_MIME_TYPE,
  getToolUiResourceUri,
} from "@modelcontextprotocol/ext-apps/app-bridge";
import { Client } from "@modelcontextprotocol/sdk/client/index.js";
import {
  StreamableHTTPClientTransport,
  StreamableHTTPError,
} from "@modelcontextprotocol/sdk/client/streamableHttp.js";
import {
  CallToolResultSchema,
  type Tool,
  ToolSchema,
} from "@modelcontextprotocol/sdk/types.js";
import { z } from "zod";
import { app, tool, uri } from "../view.json";

const replay = z.object({
  tools: z.array(ToolSchema).default([
    {
      name: tool,
      inputSchema: { type: "object" },
      _meta: { ui: { resourceUri: uri } },
    },
  ]),
  results: z.tuple([CallToolResultSchema], CallToolResultSchema),
  csp: McpUiResourceCspSchema.optional(),
});

export async function fixtures(path?: string) {
  const asset = `../../../../app/apps/${app}/priv/mcp_apps/${tool}.html`;
  if (!Bun.file(asset).size)
    throw new Error("Missing view. Run bun run build first.");
  const { tools, results, csp } = replay.parse(
    path
      ? await Bun.file(path).json()
      : {
          results: [
            {
              content: [{ type: "text", text: "Pack samples" }],
              structuredContent: {
                notes: [{ id: "n1", title: "Pack samples" }],
              },
            },
          ],
        },
  );
  const session = {
    list: async () => tools,
    read: async () => ({ html: await Bun.file(asset).text(), csp }),
    async call() {
      const result = results[0];
      if (results.length > 1) results.shift();
      return result;
    },
  };
  return {
    async discover<T>(select: (source: Discovery) => Promise<T>) {
      return { value: await select(session), call: session.call };
    },
  };
}

class RequestIdCapacityError extends StreamableHTTPError {}

function connect(url: URL, token: string) {
  const transport = new StreamableHTTPClientTransport(url, {
    // The SDK flattens non-2xx response bodies into error.message.
    async fetch(input, init) {
      const response = await fetch(input, init);
      if (init?.method === "POST" && response.status === 429) {
        const body = await response
          .clone()
          .json()
          .catch(() => null);
        if (body?.error?.data?.type === "request_id_capacity_exceeded") {
          throw new RequestIdCapacityError(429, "Request ID capacity exceeded");
        }
      }
      return response;
    },
    requestInit: {
      headers: { Authorization: `Bearer ${token}` },
      redirect: "error",
    },
  });
  const client = new Client(
    { name: "MCP Apps preview", version: "1" },
    {
      capabilities: {
        extensions: {
          "io.modelcontextprotocol/ui": { mimeTypes: [RESOURCE_MIME_TYPE] },
        },
      },
    },
  );
  return {
    ready: client.connect(transport),
    client,
    transport,
    async list() {
      const tools: Tool[] = [];
      let cursor: string | undefined;
      do {
        const page = await client.listTools({ cursor });
        tools.push(...page.tools);
        cursor = page.nextCursor;
      } while (cursor);
      return tools;
    },
    async read() {
      const { contents } = await client.readResource({ uri });
      const item = contents.find(
        (entry) => entry.uri === uri && entry.mimeType === RESOURCE_MIME_TYPE,
      );
      if (!item || !("text" in item) || !item.text)
        throw new Error("Missing MCP Apps HTML");
      const { csp } = z
        .object({ csp: McpUiResourceCspSchema.optional() })
        .parse(item._meta?.ui ?? {});
      return { html: item.text, csp };
    },
    call: (name: string) =>
      client.request(
        { method: "tools/call", params: { name, arguments: {} } },
        CallToolResultSchema,
      ),
  };
}

type Session = ReturnType<typeof connect>;
type Discovery = Pick<Session, "list" | "read">;

function expired(error: unknown) {
  return error instanceof StreamableHTTPError && error.code === 404;
}

async function terminate({ transport, client }: Session) {
  try {
    if (transport.sessionId) await transport.terminateSession();
  } catch (error) {
    if (!expired(error)) throw error;
  } finally {
    await client.close();
  }
}

export async function authenticated(
  endpoint: string,
  token: string | undefined,
) {
  const url = new URL(endpoint);
  if (!token) throw new Error("Set MCP_TOKEN for --endpoint.");
  if (
    url.protocol !== "https:" &&
    !(
      url.protocol === "http:" &&
      ["localhost", "127.0.0.1", "[::1]"].includes(url.hostname)
    )
  ) {
    throw new Error("Use HTTPS or a loopback MCP endpoint.");
  }

  let current: Session | undefined;
  let closed = false;

  const acquire = async () => {
    if (closed) throw new Error("Preview closed");
    current ??= connect(url, token);
    const session = current;
    try {
      await session.ready;
      return session;
    } catch (error) {
      if (current === session) current = undefined;
      throw error;
    }
  };
  await acquire();

  async function retire(session: Session, error: unknown) {
    if (!(error instanceof StreamableHTTPError)) return;
    // Propagate ordinary throttling even if another request retired this session.
    if (!expired(error) && !(error instanceof RequestIdCapacityError))
      throw error;
    if (closed || current !== session || !session.transport.sessionId) return;
    current = undefined;
    if (error instanceof RequestIdCapacityError) await terminate(session);
    else await session.client.close();
  }

  async function invoke(session: Session, name: string) {
    if (closed || current !== session) throw new Error("Preview closed");
    try {
      return await session.call(name);
    } catch (error) {
      await retire(session, error);
      throw error;
    }
  }

  return {
    async discover<T>(select: (source: Discovery) => Promise<T>) {
      for (let attempt = 0; ; attempt++) {
        const session = await acquire();
        if (closed) throw new Error("Preview closed");
        try {
          const value = await select(session);
          return { value, call: (name: string) => invoke(session, name) };
        } catch (error) {
          await retire(session, error);
          // Closing a retired client interrupts its other in-flight discoveries.
          if (current === session || closed || attempt > 0) throw error;
        }
      }
    },
    async close() {
      if (closed) return;
      closed = true;
      if (current) await terminate(current);
    },
  };
}

type Source = Pick<Awaited<ReturnType<typeof authenticated>>, "discover">;

function visible(entry: Tool, audience: "app" | "model") {
  const ui = McpUiToolMetaSchema.safeParse(entry._meta?.ui ?? {});
  return ui.success && (ui.data.visibility?.includes(audience) ?? true);
}

function callable(entry: Tool) {
  if (!visible(entry, "app")) return false;
  const linked = getToolUiResourceUri(entry);
  if (entry.name === tool) return linked === uri;
  return !visible(entry, "model") && (!linked || linked === uri);
}

async function describeView(source: Discovery) {
  const tools = await source.list();
  const model = tools.filter((entry) => visible(entry, "model"));
  const launch = model.find((entry) => entry.name === tool);
  if (!launch || getToolUiResourceUri(launch) !== uri)
    throw new Error("View unavailable");
  const resource = await source.read();
  return {
    ...resource,
    tool: launch,
    modelTools: model.map((entry) => entry.name),
    appTools: tools.filter(callable).map((entry) => entry.name),
  };
}

export async function openView(source: Source) {
  const { value, call } = await source.discover(describeView);
  return { ...value, result: await call(tool) };
}

export async function callFromApp(source: Source, name: string) {
  const { value, call } = await source.discover((session) => session.list());
  const entry = value.find((candidate) => candidate.name === name);
  if (!entry || !callable(entry)) throw new Error("Tool unavailable");
  return call(name);
}
