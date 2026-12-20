import { expect, test } from "bun:test";
import { noAccountRoutes, operations } from "./contract";

const query = { kind: "query", resource: "widgets" };
const list = {
  operationId: "listWidgets",
  "x-access": { scope: "api:read" },
  "x-goodbase": query,
};

test("only annotated operations opt in, and x-access sets their audience", () => {
  const spec = {
    paths: {
      "/widgets": { get: list, delete: { operationId: "deleteWidget" } },
      "/catalog": {
        get: { operationId: "catalog", security: [], "x-goodbase": query },
      },
      "/audit": {
        get: {
          ...list,
          operationId: "audit",
          "x-access": { scope: "api:read", superadmin: true },
        },
      },
    },
  };
  expect(operations(spec).map(({ id, audience }) => [id, audience])).toEqual([
    ["listWidgets", "account"],
    ["catalog", "public"],
    ["audit", "superadmin"],
  ]);
});

test("direct SDK scope follows access even without a helper policy", () => {
  const path = "/api/v1/widgets/{id}";
  const spec = {
    paths: {
      [path]: {
        parameters: [{ in: "path", name: "id" }],
        get: { "x-access": { scope: "api:read", user_scoped: true } },
        put: { "x-access": { scope: "api:write", cross_account: true } },
        delete: { "x-access": { scope: "api:write", superadmin: true } },
        head: { security: [] },
        post: {},
      },
    },
  };
  expect(noAccountRoutes(spec)).toEqual([
    { method: "GET", path },
    { method: "DELETE", path },
    { method: "HEAD", path },
  ]);
});

test("annotated operations reject unsupported headers, including inherited and referenced headers", () => {
  const locale = { in: "header", name: "X-Locale" };
  for (const item of [
    { get: { ...list, parameters: [locale] } },
    { parameters: [locale], get: { ...list, parameters: [] } },
    { parameters: [{ $ref: "#/components/parameters/Locale" }], get: list },
  ]) {
    expect(() =>
      operations({
        paths: { "/widgets": item },
        components: { parameters: { Locale: locale } },
      }),
    ).toThrow("listWidgets: invalid x-goodbase: unsupported header X-Locale");
  }
});

test("managed header names are case insensitive and SDK-only headers remain valid", () => {
  expect(
    operations({
      paths: {
        "/widgets": {
          parameters: [{ in: "header", name: "x-goodbase-account" }],
          get: { ...list, parameters: [{ in: "query", name: "locale" }] },
          post: { parameters: [{ in: "header", name: "X-Locale" }] },
        },
      },
    }),
  ).toHaveLength(1);
});

test("writes may declare Idempotency-Key, but a query may not", () => {
  const key = { in: "header", name: "Idempotency-Key", required: true };
  const submit = {
    operationId: "submitWidget",
    "x-access": { scope: "api:write" },
    parameters: [key],
  };
  expect(
    operations({
      paths: {
        "/widgets": {
          post: { ...submit, "x-goodbase": { kind: "mutation" } },
          put: {
            ...submit,
            operationId: "signWidget",
            "x-goodbase": { kind: "action" },
            parameters: [{ ...key, name: "idempotency-key" }],
          },
        },
      },
    }),
  ).toHaveLength(2);
  expect(() =>
    operations({
      paths: { "/widgets": { get: { ...list, parameters: [key] } } },
    }),
  ).toThrow(
    "listWidgets: invalid x-goodbase: unsupported header Idempotency-Key",
  );
});

test("invalid policies fail generation instead of falling back to cacheable reads", () => {
  for (const invalid of [
    { "x-access": undefined },
    { "x-goodbase": { kind: "query" } },
    { "x-goodbase": { ...query, cache: { stale_seconds: -1 } } },
    { "x-goodbase": { kind: "action", cache: { persist: true } } },
    { "x-goodbase": { kind: "mutation", invalidates: "widgets" } },
  ]) {
    expect(() =>
      operations({ paths: { "/widgets": { get: { ...list, ...invalid } } } }),
    ).toThrow("listWidgets: invalid x-goodbase");
  }
});

test("cursor metadata must match both the query parameter and the response schema", () => {
  const parse = (parameter: string, next: string) =>
    operations({
      paths: {
        "/widgets": {
          get: {
            ...list,
            "x-goodbase": {
              ...query,
              pagination: { type: "cursor", parameter, next },
            },
            parameters: [
              { in: "query", name: "start", schema: { type: "string" } },
            ],
            responses: {
              200: {
                content: {
                  "application/json": {
                    schema: { $ref: "#/components/schemas/Page" },
                  },
                },
              },
            },
          },
        },
      },
      components: {
        schemas: {
          Page: { properties: { cursor: { type: "string", nullable: true } } },
        },
      },
    });
  expect(parse("start", "cursor")).toHaveLength(1);
  expect(() => parse("after", "cursor")).toThrow("query parameter after");
  expect(() => parse("start", "next_after")).toThrow(
    "response field next_after",
  );
});
