import { afterEach, describe, expect, test } from "bun:test";
import {
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import {
  clearRegisteredNoAccountRoutes,
  createAuthFetch,
  registerNoAccountRoutes,
} from "../src/client";
import {
  CLIENT_CONTRACT_FORMAT_VERSION,
  CLIENT_CONTRACT_GENERATOR_VERSION,
  INSTALLED_TS_SDK_VERSION,
  PLUGIN_CONTRACT_FORMAT_VERSION,
  sha256Bytes,
} from "./manifest";
import {
  removeSwiftPlugin,
  syncSwiftAppContract,
  syncSwiftPluginBundle,
} from "./swift-sync";
import {
  removeWebPlugin,
  syncWebAppContract,
  syncWebPluginBundle,
} from "./web-sync";

const tempDirs: string[] = [];

function makeTempDir(prefix: string): string {
  const dir = mkdtempSync(join(tmpdir(), prefix));
  tempDirs.push(dir);
  return dir;
}

afterEach(() => {
  clearRegisteredNoAccountRoutes();
  while (tempDirs.length) {
    const dir = tempDirs.pop();
    if (dir) rmSync(dir, { recursive: true, force: true });
  }
});

const EMPTY_SPEC = {
  openapi: "3.0.0",
  info: { title: "Product API", version: "1.0.0" },
  paths: {},
  components: { schemas: {} },
};

const WIDGET_SPEC = {
  openapi: "3.0.0",
  info: { title: "Product API", version: "1.0.0" },
  paths: {
    "/api/v1/widgets": {
      get: {
        operationId: "DemoWeb.WidgetController.index",
        "x-access": { scope: "widgets:read" },
        "x-goodbase": { kind: "query", resource: "widgets" },
        responses: {
          "200": {
            description: "OK",
            content: {
              "application/json": {
                schema: { $ref: "#/components/schemas/WidgetList" },
              },
            },
          },
        },
      },
    },
  },
  components: {
    schemas: {
      WidgetList: {
        type: "object",
        properties: { data: { type: "array", items: { type: "string" } } },
        required: ["data"],
      },
    },
  },
};

const PLUGIN_A_SPEC_V1 = {
  openapi: "3.0.0",
  info: { title: "Acme Billing", version: "1.0.0" },
  paths: {
    "/api/v1/acme/invoices": {
      get: {
        operationId: "AcmeWeb.InvoiceController.index",
        "x-access": { scope: "invoices:read" },
        "x-goodbase": { kind: "query", resource: "acme.invoices" },
        responses: {
          "200": {
            description: "OK",
            content: {
              "application/json": {
                schema: { $ref: "#/components/schemas/InvoiceList" },
              },
            },
          },
        },
      },
    },
  },
  components: {
    schemas: {
      InvoiceList: {
        type: "object",
        properties: { items: { type: "array", items: { type: "string" } } },
        required: ["items"],
      },
    },
  },
};

const PLUGIN_A_SPEC_V2 = {
  ...PLUGIN_A_SPEC_V1,
  info: { title: "Acme Billing", version: "2.0.0" },
  paths: {
    ...PLUGIN_A_SPEC_V1.paths,
    "/api/v1/acme/invoices/{id}": {
      get: {
        operationId: "AcmeWeb.InvoiceController.show",
        "x-access": { scope: "invoices:read" },
        "x-goodbase": { kind: "query", resource: "acme.invoices" },
        parameters: [
          {
            name: "id",
            in: "path",
            required: true,
            schema: { type: "string" },
          },
        ],
        responses: {
          "200": {
            description: "OK",
            content: {
              "application/json": {
                schema: { $ref: "#/components/schemas/InvoiceList" },
              },
            },
          },
        },
      },
    },
  },
};

// Plugin B intentionally includes a superadmin route without x-goodbase to
// verify account-header omission via noAccountRoutes registration.
const PLUGIN_B_SPEC = {
  openapi: "3.0.0",
  info: { title: "Ops Audit", version: "1.0.0" },
  paths: {
    "/api/v1/ops/audit-logs": {
      get: {
        operationId: "OpsWeb.AuditController.index",
        "x-access": { scope: "ops:read", superadmin: true },
        responses: {
          "200": {
            description: "OK",
            content: {
              "application/json": {
                schema: { $ref: "#/components/schemas/AuditList" },
              },
            },
          },
        },
      },
    },
    "/api/v1/ops/account-events": {
      get: {
        operationId: "OpsWeb.EventController.index",
        "x-access": { scope: "ops:read" },
        "x-goodbase": { kind: "query", resource: "ops.events" },
        responses: {
          "200": {
            description: "OK",
            content: {
              "application/json": {
                schema: { $ref: "#/components/schemas/AuditList" },
              },
            },
          },
        },
      },
    },
  },
  components: {
    schemas: {
      AuditList: {
        type: "object",
        properties: { entries: { type: "array", items: { type: "string" } } },
        required: ["entries"],
      },
    },
  },
};

function writeContractBundle(
  dir: string,
  options: {
    spec: Record<string, unknown>;
    searchTs?: string;
    manifestOverrides?: Record<string, unknown>;
  },
): string {
  mkdirSync(dir, { recursive: true });
  const openapiRaw = `${JSON.stringify(options.spec, null, 2)}\n`;
  writeFileSync(join(dir, "openapi.app.json"), openapiRaw, "utf8");
  const sha256: Record<string, string> = {
    "openapi.app.json": sha256Bytes(openapiRaw),
  };
  if (options.searchTs !== undefined) {
    writeFileSync(join(dir, "search.gen.ts"), options.searchTs, "utf8");
    sha256["search.gen.ts"] = sha256Bytes(options.searchTs);
  }
  const manifest = {
    formatVersion: CLIENT_CONTRACT_FORMAT_VERSION,
    backendRevision: "test-rev-0001",
    sdkVersions: {
      typescript: INSTALLED_TS_SDK_VERSION,
      swift: INSTALLED_TS_SDK_VERSION,
      rust: INSTALLED_TS_SDK_VERSION,
    },
    generatorVersion: CLIENT_CONTRACT_GENERATOR_VERSION,
    searchEnabled: options.searchTs !== undefined,
    sha256,
    ...(options.manifestOverrides ?? {}),
  };
  writeFileSync(
    join(dir, "manifest.json"),
    `${JSON.stringify(manifest, null, 2)}\n`,
    "utf8",
  );
  return dir;
}

function writePluginBundle(
  dir: string,
  id: string,
  version: string,
  spec: Record<string, unknown>,
  manifestOverrides: Record<string, unknown> = {},
): string {
  mkdirSync(dir, { recursive: true });
  const raw = `${JSON.stringify(spec, null, 2)}\n`;
  writeFileSync(join(dir, "openapi.json"), raw, "utf8");
  const manifest = {
    formatVersion: PLUGIN_CONTRACT_FORMAT_VERSION,
    kind: "plugin-contract",
    id,
    version,
    digest: sha256Bytes(raw),
    openapi: "openapi.json",
    ...manifestOverrides,
  };
  writeFileSync(
    join(dir, "manifest.json"),
    `${JSON.stringify(manifest, null, 2)}\n`,
    "utf8",
  );
  return dir;
}

describe("Web client contract sync (spec-app)", () => {
  test("idempotent generation, populated->empty and search on->off cleanup, and invalid manifest preservation", async () => {
    const clientRoot = makeTempDir("gb-web-client-");
    const handWrittenPath = join(clientRoot, "src", "app", "api", "custom.ts");
    mkdirSync(join(clientRoot, "src", "app", "api"), { recursive: true });
    writeFileSync(handWrittenPath, "export const customHelper = 42;\n", "utf8");

    const searchTs =
      'declare module "@agoodway/goodbase-react" { interface GoodBaseSearchResourceMap { widgets: { id: string }; } }\nexport {};\n';

    const populated = writeContractBundle(makeTempDir("gb-contract-pop-"), {
      spec: WIDGET_SPEC,
      searchTs,
    });

    const first = await syncWebAppContract(populated, clientRoot);
    expect(first).toEqual({ pathCount: 1, searchEnabled: true });

    const genPath = join(
      clientRoot,
      "src",
      "app",
      "api",
      "generated",
      "goodbase.gen.ts",
    );
    const searchPath = join(clientRoot, "src", "app", "api", "search.gen.ts");
    const firstGen = readFileSync(genPath, "utf8");
    const firstSearch = readFileSync(searchPath, "utf8");

    // Generate a second time and require byte-identical output
    await syncWebAppContract(populated, clientRoot);
    expect(readFileSync(genPath, "utf8")).toBe(firstGen);
    expect(readFileSync(searchPath, "utf8")).toBe(firstSearch);
    expect(readFileSync(handWrittenPath, "utf8")).toBe(
      "export const customHelper = 42;\n",
    );

    // Every invalid manifest condition must fail BEFORE mutating the last good output
    const badFormat = writeContractBundle(makeTempDir("gb-bad-fmt-"), {
      spec: EMPTY_SPEC,
      manifestOverrides: { formatVersion: 99 },
    });
    await expect(syncWebAppContract(badFormat, clientRoot)).rejects.toThrow(
      /formatVersion/,
    );

    const badGenVer = writeContractBundle(makeTempDir("gb-bad-gen-"), {
      spec: EMPTY_SPEC,
      manifestOverrides: { generatorVersion: "99" },
    });
    await expect(syncWebAppContract(badGenVer, clientRoot)).rejects.toThrow(
      /generatorVersion/,
    );

    const badSdk = writeContractBundle(makeTempDir("gb-bad-sdk-"), {
      spec: EMPTY_SPEC,
      manifestOverrides: {
        sdkVersions: { typescript: "0.9.0", swift: "0.9.0", rust: "0.9.0" },
      },
    });
    await expect(syncWebAppContract(badSdk, clientRoot)).rejects.toThrow(
      /Incompatible typescript SDK/,
    );

    const badDigest = writeContractBundle(makeTempDir("gb-bad-sha-"), {
      spec: EMPTY_SPEC,
    });
    writeFileSync(
      join(badDigest, "openapi.app.json"),
      '{"openapi":"3.0.0","paths":{"/tampered":{}}}\n',
    );
    await expect(syncWebAppContract(badDigest, clientRoot)).rejects.toThrow(
      /digest mismatch/,
    );

    const missingSearchFile = writeContractBundle(
      makeTempDir("gb-missing-search-"),
      {
        spec: EMPTY_SPEC,
        searchTs,
      },
    );
    rmSync(join(missingSearchFile, "search.gen.ts"));
    await expect(
      syncWebAppContract(missingSearchFile, clientRoot),
    ).rejects.toThrow(/searchEnabled=true.*missing/);

    const straySearchFile = writeContractBundle(
      makeTempDir("gb-stray-search-"),
      {
        spec: EMPTY_SPEC,
      },
    );
    writeFileSync(join(straySearchFile, "search.gen.ts"), "// stray\n");
    await expect(
      syncWebAppContract(straySearchFile, clientRoot),
    ).rejects.toThrow(/searchEnabled=false.*present/);

    // Last good output and hand-written files remain completely intact after all failures
    expect(readFileSync(genPath, "utf8")).toBe(firstGen);
    expect(readFileSync(searchPath, "utf8")).toBe(firstSearch);
    expect(readFileSync(handWrittenPath, "utf8")).toBe(
      "export const customHelper = 42;\n",
    );

    // Switch populated -> empty and search on -> off: stale files must disappear
    const empty = writeContractBundle(makeTempDir("gb-contract-empty-"), {
      spec: EMPTY_SPEC,
    });
    const second = await syncWebAppContract(empty, clientRoot);
    expect(second).toEqual({ pathCount: 0, searchEnabled: false });
    expect(existsSync(join(clientRoot, "src", "app", "api", "generated"))).toBe(
      false,
    );
    expect(existsSync(searchPath)).toBe(false);
    expect(readFileSync(handWrittenPath, "utf8")).toBe(
      "export const customHelper = 42;\n",
    );
  });
});

describe("iOS client contract sync (spec-app)", () => {
  test("idempotent generation, populated->empty cleanup, and invalid manifest preservation", async () => {
    const iosRoot = makeTempDir("gb-ios-client-");
    const productDir = join(iosRoot, "Sources", "ProductAPI");
    mkdirSync(productDir, { recursive: true });
    const handWritten = join(productDir, "CustomHelper.swift");
    writeFileSync(handWritten, "public enum CustomHelper {}\n", "utf8");

    const populated = writeContractBundle(makeTempDir("gb-ios-pop-"), {
      spec: WIDGET_SPEC,
    });
    await syncSwiftAppContract(populated, iosRoot);

    const opsPath = join(productDir, "Operations.generated.swift");
    const firstOps = readFileSync(opsPath, "utf8");
    expect(firstOps).toContain("public func widgetIndex(");

    await syncSwiftAppContract(populated, iosRoot);
    expect(readFileSync(opsPath, "utf8")).toBe(firstOps);

    // Reject incompatible Swift SDK version without modifying existing generated output
    const badSwift = writeContractBundle(makeTempDir("gb-ios-bad-"), {
      spec: EMPTY_SPEC,
      manifestOverrides: {
        sdkVersions: {
          typescript: INSTALLED_TS_SDK_VERSION,
          swift: "2.0.0",
          rust: INSTALLED_TS_SDK_VERSION,
        },
      },
    });
    await expect(syncSwiftAppContract(badSwift, iosRoot)).rejects.toThrow(
      /Incompatible swift SDK/,
    );
    expect(readFileSync(opsPath, "utf8")).toBe(firstOps);

    // Switch populated -> empty: removes widgetIndex while keeping AccountOperations and hand-written Swift file
    const empty = writeContractBundle(makeTempDir("gb-ios-empty-"), {
      spec: EMPTY_SPEC,
    });
    await syncSwiftAppContract(empty, iosRoot);
    const emptyOps = readFileSync(opsPath, "utf8");
    expect(emptyOps).toContain("public struct AccountOperations");
    expect(emptyOps).not.toContain("widgetIndex");
    expect(readFileSync(handWritten, "utf8")).toBe(
      "public enum CustomHelper {}\n",
    );
  });
});

describe("Independent plugin contract bundles (Web & iOS)", () => {
  test("two plugins coexist, upgrade/remove isolates changes, and superadmin plugin routes omit account header", async () => {
    const webRoot = makeTempDir("gb-web-plugins-");
    const iosRoot = makeTempDir("gb-ios-plugins-");
    mkdirSync(join(iosRoot, "Starter"), { recursive: true });

    const appContract = writeContractBundle(makeTempDir("gb-app-base-"), {
      spec: WIDGET_SPEC,
    });
    await syncWebAppContract(appContract, webRoot);
    await syncSwiftAppContract(appContract, iosRoot);

    const appWebBefore = readFileSync(
      join(webRoot, "src", "app", "api", "generated", "goodbase.gen.ts"),
      "utf8",
    );
    const appIosBefore = readFileSync(
      join(iosRoot, "Sources", "ProductAPI", "Operations.generated.swift"),
      "utf8",
    );

    const bundleA1 = writePluginBundle(
      makeTempDir("gb-plugin-a1-"),
      "acme.billing",
      "1.0.0",
      PLUGIN_A_SPEC_V1,
    );
    const bundleB = writePluginBundle(
      makeTempDir("gb-plugin-b-"),
      "ops.audit",
      "1.0.0",
      PLUGIN_B_SPEC,
    );

    await syncWebPluginBundle(bundleA1, webRoot);
    await syncWebPluginBundle(bundleB, webRoot);
    await syncSwiftPluginBundle(bundleA1, iosRoot);
    await syncSwiftPluginBundle(bundleB, iosRoot);

    const pluginBWebPath = join(
      webRoot,
      "src",
      "plugins",
      "ops-audit",
      "generated",
      "account-scope.gen.ts",
    );
    const pluginBEntryPath = join(
      webRoot,
      "src",
      "plugins",
      "ops-audit",
      "generated",
      "plugin.gen.ts",
    );
    const pluginBWebBefore = readFileSync(pluginBWebPath, "utf8");
    expect(readFileSync(pluginBEntryPath, "utf8")).toContain(
      "registerNoAccountRoutes",
    );
    expect(pluginBWebBefore).toContain("ops\\/audit-logs");

    // Verify registered superadmin plugin route omits X-Goodbase-Account while account route keeps it
    const { noAccountRoutes: pluginBRoutes } = await import(pluginBWebPath);
    registerNoAccountRoutes(pluginBRoutes);
    const seenHeaders: Record<string, string | null> = {};
    const authFetch = createAuthFetch({
      baseUrl: "https://api.example.test",
      getAccessToken: () => "tok",
      getAccountSlug: () => "acme",
      fetch: (async (input: RequestInfo | URL, init?: RequestInit) => {
        const req = input instanceof Request ? input : new Request(input, init);
        seenHeaders[new URL(req.url).pathname] =
          req.headers.get("X-Goodbase-Account");
        return new Response("{}", { status: 200 });
      }) as typeof fetch,
    });
    await authFetch("https://api.example.test/api/v1/ops/audit-logs");
    await authFetch("https://api.example.test/api/v1/ops/account-events");
    expect(seenHeaders["/api/v1/ops/audit-logs"]).toBeNull();
    expect(seenHeaders["/api/v1/ops/account-events"]).toBe("acme");

    const pluginBIosPath = join(
      iosRoot,
      "Sources",
      "Plugins",
      "OpsAuditPluginAPI",
      "Operations.generated.swift",
    );
    const pluginBIosBefore = readFileSync(pluginBIosPath, "utf8");
    const xcodegenBefore = readFileSync(
      join(iosRoot, "Starter", "plugins.generated.yml"),
      "utf8",
    );
    expect(xcodegenBefore).toContain("AcmeBillingPluginAPI");
    expect(xcodegenBefore).toContain("OpsAuditPluginAPI");

    // Upgrade plugin A -> only plugin A changes; plugin B and product stay byte-identical
    const bundleA2 = writePluginBundle(
      makeTempDir("gb-plugin-a2-"),
      "acme.billing",
      "2.0.0",
      PLUGIN_A_SPEC_V2,
    );
    await syncWebPluginBundle(bundleA2, webRoot);
    await syncSwiftPluginBundle(bundleA2, iosRoot);

    expect(
      readFileSync(
        join(webRoot, "src", "plugins", "acme-billing", "plugin.json"),
        "utf8",
      ),
    ).toContain('"2.0.0"');
    expect(readFileSync(pluginBWebPath, "utf8")).toBe(pluginBWebBefore);
    expect(readFileSync(pluginBIosPath, "utf8")).toBe(pluginBIosBefore);
    expect(
      readFileSync(
        join(webRoot, "src", "app", "api", "generated", "goodbase.gen.ts"),
        "utf8",
      ),
    ).toBe(appWebBefore);
    expect(
      readFileSync(
        join(iosRoot, "Sources", "ProductAPI", "Operations.generated.swift"),
        "utf8",
      ),
    ).toBe(appIosBefore);

    // Remove plugin A -> plugin B and product remain intact; XcodeGen fragment drops A only
    await removeWebPlugin("acme.billing", webRoot);
    await removeSwiftPlugin("acme.billing", iosRoot);
    expect(existsSync(join(webRoot, "src", "plugins", "acme-billing"))).toBe(
      false,
    );
    expect(
      existsSync(join(iosRoot, "Sources", "Plugins", "AcmeBillingPluginAPI")),
    ).toBe(false);
    expect(readFileSync(pluginBWebPath, "utf8")).toBe(pluginBWebBefore);
    const xcodegenAfter = readFileSync(
      join(iosRoot, "Starter", "plugins.generated.yml"),
      "utf8",
    );
    expect(xcodegenAfter).not.toContain("AcmeBillingPluginAPI");
    expect(xcodegenAfter).toContain("OpsAuditPluginAPI");
  });
});
