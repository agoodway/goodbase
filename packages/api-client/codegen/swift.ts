import { utils } from "@hey-api/openapi-ts";
import { z } from "zod";
import { type Operation, document, operations } from "./contract";

const operationId = z.object({
  operationId: z.string(),
  parameters: z.array(z.unknown()).default([]),
});
const forbiddenAccount = z.object({
  in: z.literal("header"),
  name: z.literal("X-Goodbase-Account"),
  schema: z.object({ not: z.strictObject({}) }),
});
const endpoint = z.object({
  parameters: z
    .array(
      z.object({
        in: z.string(),
        name: z.string(),
      }),
    )
    .default([]),
  requestBody: z
    .object({
      content: z.record(z.string(), z.unknown()),
      required: z.boolean().optional(),
    })
    .optional(),
  responses: z.record(
    z.string(),
    z.object({
      content: z
        .record(
          z.string(),
          z.object({
            schema: z.object({ $ref: z.string().optional() }).optional(),
          }),
        )
        .optional(),
    }),
  ),
});
type Endpoint = z.infer<typeof endpoint>;
const success = new Map([
  ["200", "ok"],
  ["201", "created"],
  ["202", "accepted"],
  ["204", "noContent"],
]);

function identifier(value: string) {
  if (!/^[A-Za-z][A-Za-z0-9_]*$/.test(value))
    throw new Error(`Unsupported Swift identifier: ${value}`);
  return value;
}

function property(value: string) {
  return identifier(utils.stringCase({ case: "camelCase", value }));
}

function method({ id, policy }: Operation, name: string, raw: Endpoint) {
  const codes = Object.keys(raw.responses).filter((code) =>
    code.startsWith("2"),
  );
  const code = codes[0] ?? "";
  const status = success.get(code);
  if (codes.length !== 1 || !status)
    throw new Error(`${id}: expected one 200, 201, 202 or 204 response`);
  const ref = raw.responses[code]?.content?.["application/json"]?.schema?.$ref;
  if (
    !ref?.startsWith("#/components/schemas/") &&
    (code !== "204" || policy.kind === "query")
  ) {
    throw new Error(`${id}: expected a named JSON response schema`);
  }
  const type = ref
    ? `Components.Schemas.${identifier(ref.slice("#/components/schemas/".length))}`
    : "Void";
  const call = `try await client.${name}(input).${status}${ref ? ".body.json" : ""}`;
  const signature = `public func ${name}(_ input: Operations.${name}.Input`;
  if (policy.kind !== "query") {
    const resources =
      policy.kind === "mutation" ? (policy.invalidates ?? []) : [];
    const cache = resources.length ? ", cache: any QueryInvalidating" : "";
    const save = ref && resources.length;
    const statements = [
      `${!ref ? "_ = " : save ? "let result = " : ""}${call}`,
      ...resources.map(
        (resource) => `await cache.invalidate(scope.key("${resource}"))`,
      ),
    ];
    if (save) statements.push("return result");
    return `    @MainActor
    ${signature}${cache}) async throws -> ${type} {
        ${statements.join("\n        ")}
    }`;
  }

  const args = raw.parameters
    .filter((p) => p.in === "path" || p.in === "query")
    .map((p) => `try scope.argument(input.${p.in}.${property(p.name)})`);
  let body = "";
  if (raw.requestBody) {
    if (Object.keys(raw.requestBody.content).join() !== "application/json")
      throw new Error(`${id}: expected JSON request body`);
    body = `        let bodyKey: QueryKeyValue = switch input.body {
        case .json(let payload): try scope.argument(payload)${raw.requestBody.required ? "" : "\n        case nil: .null"}
        }
`;
    args.push("bodyKey");
  }
  const stale = policy.cache?.stale_seconds;
  const page = policy.pagination;
  const next = page
    ? `

    public func ${name}Next(_ input: Operations.${name}.Input, after page: ${type}) -> Operations.${name}.Input? {
        guard let cursor = page.${property(page.next)} else { return nil }
        var next = input
        next.query.${property(page.parameter)} = cursor
        return next
    }`
    : "";
  return `    ${signature})${args.length ? " throws" : ""} -> QueryOptions<${type}> {
${body}        let key = scope.key("${policy.resource}", .string(Operations.${name}.id)${args.map((arg) => `,\n            ${arg}`).join("")})
        return QueryOptions(key: key, ${stale === undefined ? "" : `staleTime: .seconds(${stale}), `}meta: ["persist": ${policy.cache?.persist === true}]) { _ in
            ${call}
        }
    }${next}`;
}

function group(audience: string, methods: string[]) {
  const account = audience === "account";
  return `public struct ${audience[0]?.toUpperCase()}${audience.slice(1)}Operations: Sendable {
    private let scope: OperationScope
    private let client: Client
    public var scopeKey: QueryKey { scope.scopeKey }

    public init(serverURL: URL, userID: String${audience === "public" ? "? = nil" : ""}${account ? ", accountID: String, accountSlug: String" : ""},
                transport: any ClientTransport, middlewares: [any ClientMiddleware] = []) {
        scope = OperationScope("${audience}", serverURL: serverURL, userID: userID${account ? ", accountID: accountID, accountSlug: accountSlug" : ""})
        client = Client(serverURL: serverURL, configuration: .init(dateTranscoder: PhoenixDates()),
                        transport: transport, middlewares: middlewares + [scope])
    }

${methods.join("\n\n")}
}`;
}

export function swift(spec: unknown) {
  const annotated = operations(spec);
  const { paths } = document.parse(spec);
  const mobile = new Map<string, unknown>();
  for (const item of Object.values(paths)) {
    for (const [verb, value] of Object.entries(item)) {
      if (!/^(get|post|put|patch|delete|head|options|trace)$/.test(verb))
        continue;
      const op = operationId.parse(value);
      // The mobile client always names an account, which these operations forbid.
      if (op.parameters.some((p) => forbiddenAccount.safeParse(p).success))
        continue;
      mobile.set(op.operationId, value);
    }
  }
  const names = new Map<string, string>();
  // The starter binds its product client before the first product route exists.
  const groups = new Map<string, string[]>([["account", []]]);
  for (const op of annotated) {
    const raw = mobile.get(op.id);
    if (!raw) throw new Error(`${op.id}: not available to mobile clients`);
    const short = op.id.replace(/^.*\.([^.]+)Controller\./, "$1_");
    const name = property(short.replace(/^(.+)_\1$/i, "$1"));
    if (names.has(name))
      throw new Error(`${op.id}: duplicate Swift name ${name}`);
    names.set(name, op.id);
    const methods = groups.get(op.audience) ?? [];
    methods.push(method(op, name, endpoint.parse(raw)));
    groups.set(op.audience, methods);
  }
  const config = {
    generate: ["types", "client"],
    accessModifier: "public",
    namingStrategy: "idiomatic",
    nameOverrides: Object.fromEntries(
      Array.from(names, ([name, id]) => [id, name]),
    ),
    ...(mobile.size && { filter: { operations: [...mobile.keys()] } }),
  };
  const code = [
    "// Generated from x-goodbase; do not edit.",
    "import Foundation\nimport GoodBaseScope\nimport Kouch\nimport OpenAPIRuntime",
    ...Array.from(groups, ([audience, methods]) => group(audience, methods)),
  ];
  return { config, source: `${code.join("\n\n")}\n` };
}

if (import.meta.main) {
  const path = Bun.argv[2];
  const { config, source } = swift(
    await Bun.file(`${path}/openapi.json`).json(),
  );
  await Bun.write(
    `${path}/openapi-generator-config.yaml`,
    `${JSON.stringify(config, null, 2)}\n`,
  );
  await Bun.write(`${path}/Operations.generated.swift`, source);
}
