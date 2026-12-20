import { expect, test } from "bun:test";
import { swift } from "./swift";

const sdkSources = `${import.meta.dir}/../../../sdks/swift/Sources`;

test("web and Swift SDK ship the same upstream OpenAPI contract", async () => {
  const web = await Bun.file(`${import.meta.dir}/../openapi.json`).json();
  expect(
    await Bun.file(`${sdkSources}/GoodBaseAPI/openapi.json`).json(),
  ).toEqual(web);
});

test("GoodBaseAPI helpers and Apple plugin configuration match its snapshot", async () => {
  const file = (name: string) => Bun.file(`${sdkSources}/GoodBaseAPI/${name}`);
  const { config, source } = swift(await file("openapi.json").json());
  expect(await file("Operations.generated.swift").text()).toBe(source);
  expect(await file("openapi-generator-config.yaml").text()).toBe(
    `${JSON.stringify(config, null, 2)}\n`,
  );
});

test("inline empty, query, mutation, and paginated product fixtures generate public Sendable Swift helpers", () => {
  const empty = swift({ openapi: "3.0.0", paths: {} });
  expect(empty.source).toContain("public struct AccountOperations: Sendable");
  expect(empty.config.accessModifier).toBe("public");

  const full = swift({
    openapi: "3.0.0",
    paths: {
      "/api/v1/items": {
        get: {
          operationId: "DemoWeb.ItemController.index",
          "x-access": { scope: "items:read" },
          "x-goodbase": {
            kind: "query",
            resource: "items",
            cache: { persist: true, stale_seconds: 30 },
            pagination: {
              type: "cursor",
              parameter: "after",
              next: "next_after",
            },
          },
          parameters: [
            { name: "after", in: "query", schema: { type: "string" } },
          ],
          responses: {
            "200": {
              content: {
                "application/json": {
                  schema: { $ref: "#/components/schemas/ItemPage" },
                },
              },
            },
          },
        },
        post: {
          operationId: "DemoWeb.ItemController.create",
          "x-access": { scope: "items:write" },
          "x-goodbase": { kind: "mutation", invalidates: ["items"] },
          responses: {
            "201": {
              content: {
                "application/json": {
                  schema: { $ref: "#/components/schemas/Item" },
                },
              },
            },
          },
        },
      },
    },
    components: {
      schemas: {
        Item: { type: "object", properties: { id: { type: "string" } } },
        ItemPage: {
          type: "object",
          properties: { next_after: { type: "string" } },
        },
      },
    },
  });

  expect(full.source).toContain("import GoodBaseScope");
  expect(full.source).toContain("public func itemIndex(");
  expect(full.source).toContain("public func itemIndexNext(");
  expect(full.source).toContain("public func itemCreate(");
  expect(full.source).toContain('await cache.invalidate(scope.key("items"))');
});
