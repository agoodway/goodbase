import { z } from "zod";

const resource = z.string().regex(/^[a-z][a-z0-9_.-]*$/);
const field = z.string().regex(/^[a-z][a-zA-Z0-9_]*$/);
const policy = z.discriminatedUnion("kind", [
  z.strictObject({
    kind: z.literal("query"),
    resource,
    cache: z
      .strictObject({
        persist: z.boolean().optional(),
        stale_seconds: z
          .int()
          .min(0)
          .max(Math.floor(0x7fffffff / 1000))
          .optional(),
      })
      .optional(),
    pagination: z
      .strictObject({
        type: z.literal("cursor"),
        parameter: field,
        next: field,
      })
      .optional(),
  }),
  z.strictObject({
    kind: z.literal("mutation"),
    invalidates: z.array(resource).optional(),
  }),
  z.strictObject({
    kind: z.literal("action"),
    cache: z.strictObject({ persist: z.literal(false) }).optional(),
  }),
]);

export interface Operation {
  id: string;
  path: string;
  method: string;
  audience: "account" | "user" | "public" | "superadmin";
  permission?: string;
  scope?: string;
  policy: z.infer<typeof policy>;
}

const schema = z.object({
  $ref: z.string().optional(),
  properties: z
    .record(z.string(), z.object({ type: z.string().optional() }))
    .optional(),
});
export const document = z.object({
  paths: z.record(z.string(), z.record(z.string(), z.unknown())),
  components: z
    .object({
      schemas: z.record(z.string(), z.unknown()).optional(),
      parameters: z.record(z.string(), z.unknown()).optional(),
    })
    .optional(),
});
const accessRule = z.object({
  "x-access": z
    .object({
      scope: z.string(),
      permission: z.string().optional(),
      user_scoped: z.boolean().optional(),
      superadmin: z.boolean().optional(),
    })
    .optional(),
  security: z.array(z.unknown()).optional(),
});
const declaration = accessRule.extend({
  operationId: z.string().min(1),
  "x-goodbase": policy,
});
const parameter = z.object({ in: z.string(), name: z.string() });
const parameters = z
  .array(z.union([z.object({ $ref: z.string() }), parameter]))
  .default([]);
const cursorOperation = z.object({
  parameters: z.array(
    z.object({
      name: z.string(),
      in: z.string(),
      schema: z.object({ type: z.string().optional() }),
    }),
  ),
  responses: z.object({
    "200": z.object({
      content: z.object({ "application/json": z.object({ schema }) }),
    }),
  }),
});

function audienceFor(
  rule: z.infer<typeof accessRule>,
): Operation["audience"] | undefined {
  const access = rule["x-access"];
  if (!access) return rule.security?.length === 0 ? "public" : undefined;
  if (access.user_scoped) return "user";
  return access.superadmin ? "superadmin" : "account";
}

/** Direct SDK calls also cover endpoints without x-goodbase helpers. */
export function noAccountRoutes(spec: unknown) {
  const { paths } = document.parse(spec);
  const routes: { method: string; path: string }[] = [];
  for (const [path, item] of Object.entries(paths)) {
    for (const [method, raw] of Object.entries(item)) {
      if (!/^(get|post|put|patch|delete|head|options|trace)$/.test(method))
        continue;
      const audience = audienceFor(accessRule.parse(raw));
      if (audience && audience !== "account")
        routes.push({ method: method.toUpperCase(), path });
    }
  }
  return routes;
}

/** Both generators validate the same opt-in subset; leave other operations to the SDK. */
export function operations(spec: unknown): Operation[] {
  const { paths, components } = document.parse(spec);
  const result: Operation[] = [];
  const ids = new Set<string>();
  for (const [path, item] of Object.entries(paths)) {
    for (const [method, raw] of Object.entries(item)) {
      if (!raw || typeof raw !== "object" || !("x-goodbase" in raw)) continue;
      const id = "operationId" in raw ? raw.operationId : `${method} ${path}`;
      function fail(reason: string): never {
        throw new Error(`${id}: invalid x-goodbase: ${reason}`);
      }
      const parsed = declaration.safeParse(raw);
      if (!parsed.success) fail(parsed.error.message);
      const {
        operationId,
        "x-access": access,
        "x-goodbase": policy,
      } = parsed.data;
      if (ids.has(operationId)) fail("duplicate operationId");
      ids.add(operationId);
      const audience = audienceFor(parsed.data);
      if (!audience) fail("expected x-access or explicit public security");
      for (const source of [item, raw]) {
        if (!("parameters" in source)) continue;
        const params = parameters.safeParse(source.parameters);
        if (!params.success) fail(params.error.message);
        for (const entry of params.data) {
          let param = entry;
          if ("$ref" in param) {
            const name = /^#\/components\/parameters\/([^/]+)$/.exec(
              param.$ref,
            )?.[1];
            const resolved = parameter.safeParse(
              name && components?.parameters?.[name],
            );
            if (!resolved.success) fail(`unresolved parameter ${param.$ref}`);
            param = resolved.data;
          }
          if (param.in !== "header") continue;
          const name = param.name.toLowerCase();
          // A write's Idempotency-Key is a caller argument, like its body:
          // generated clients pass it through so a retry replays the request.
          // Query keys omit headers, so reads may not depend on one.
          const caller = name === "idempotency-key" && policy.kind !== "query";
          if (name !== "x-goodbase-account" && !caller)
            fail(
              `unsupported header ${param.name}; only X-Goodbase-Account and a write's Idempotency-Key are supported`,
            );
        }
      }
      if (policy.kind === "query" && policy.pagination) {
        const { parameter, next } = policy.pagination;
        const page = cursorOperation.safeParse(raw);
        if (
          !page.success ||
          !page.data.parameters.some(
            (p) =>
              p.in === "query" &&
              p.name === parameter &&
              p.schema.type === "string",
          )
        ) {
          fail(
            `expected string query parameter ${parameter} and JSON 200 response`,
          );
        }
        const response =
          page.data.responses["200"].content["application/json"].schema;
        const name = response.$ref?.replace(/^#\/components\/schemas\//, "");
        const body = name
          ? schema.safeParse(components?.schemas?.[name]).data
          : response;
        if (body?.properties?.[next]?.type !== "string")
          fail(`expected string response field ${next}`);
      }
      result.push({
        id: operationId,
        path,
        method,
        policy,
        scope: access?.scope,
        permission: access?.permission,
        audience,
      });
    }
  }
  return result;
}
