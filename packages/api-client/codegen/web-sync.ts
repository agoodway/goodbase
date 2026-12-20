import { cp, mkdir, mkdtemp, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { createClient, defineConfig } from "@hey-api/openapi-ts";
import { generateAccountMatchers, generateWeb } from "../generate-web";
import {
  INSTALLED_TS_SDK_VERSION,
  pluginSlug,
  validateClientContract,
  validatePluginBundle,
} from "./manifest";

export interface SyncWebOptions {
  installedSdkVersion?: string;
}

/**
 * Validate a backend-exported client contract directory and atomically update
 * the web client's `src/app/api/{openapi.app.json,generated/,search.gen.ts}`
 * without touching hand-written files.
 */
export async function syncWebAppContract(
  contractDir: string,
  clientRoot: string,
  options: SyncWebOptions = {},
): Promise<{ pathCount: number; searchEnabled: boolean }> {
  const validated = validateClientContract(contractDir, {
    target: "typescript",
    installedSdkVersion:
      options.installedSdkVersion ?? INSTALLED_TS_SDK_VERSION,
  });

  const root = resolve(clientRoot);
  const apiDir = join(root, "src", "app", "api");
  const paths = validated.openapi.paths as Record<string, unknown>;
  const pathCount = Object.keys(paths).length;

  const staging = await mkdtemp(join(tmpdir(), "gb-web-app-stage-"));
  try {
    const stagedSpecPath = join(staging, "openapi.app.json");
    const stagedGeneratedDir = join(staging, "generated");
    await writeFile(stagedSpecPath, validated.openapiRaw, "utf8");

    if (pathCount > 0) {
      const config = await defineConfig({
        input: stagedSpecPath,
        output: { path: stagedGeneratedDir, clean: true },
        plugins: [
          "@hey-api/typescript",
          "@hey-api/client-fetch",
          "@hey-api/sdk",
          "@tanstack/react-query",
        ],
      });
      await createClient(config);
      await writeFile(
        join(stagedGeneratedDir, "client.gen.ts"),
        'export { client } from "@agoodway/goodbase-api-client";\n',
        "utf8",
      );
      await generateWeb(validated.openapi, stagedGeneratedDir);
    }

    // All validation and staging succeeded; now update destination atomically.
    await mkdir(apiDir, { recursive: true });
    await writeFile(
      join(apiDir, "openapi.app.json"),
      validated.openapiRaw,
      "utf8",
    );

    const targetGeneratedDir = join(apiDir, "generated");
    await rm(targetGeneratedDir, { recursive: true, force: true });
    if (pathCount > 0) {
      await cp(stagedGeneratedDir, targetGeneratedDir, { recursive: true });
    }

    const targetSearchPath = join(apiDir, "search.gen.ts");
    if (
      validated.manifest.searchEnabled &&
      validated.searchTypesRaw !== undefined
    ) {
      await writeFile(targetSearchPath, validated.searchTypesRaw, "utf8");
    } else {
      await rm(targetSearchPath, { force: true });
    }

    return { pathCount, searchEnabled: validated.manifest.searchEnabled };
  } finally {
    await rm(staging, { recursive: true, force: true });
  }
}

/**
 * Validate a plugin contract bundle and generate an isolated plugin client
 * under `src/plugins/<slug>/generated/`, reusing `@agoodway/goodbase-api-client`'s
 * authenticated transport and registering any user_scoped/superadmin/public
 * plugin routes via `registerNoAccountRoutes`.
 */
export async function syncWebPluginBundle(
  bundleDir: string,
  clientRoot: string,
): Promise<{ id: string; slug: string; version: string; pathCount: number }> {
  const validated = validatePluginBundle(bundleDir);
  const slug = pluginSlug(validated.manifest.id);
  const root = resolve(clientRoot);
  const pluginDir = join(root, "src", "plugins", slug);
  const paths = validated.openapi.paths as Record<string, unknown>;
  const pathCount = Object.keys(paths).length;

  const staging = await mkdtemp(join(tmpdir(), "gb-web-plugin-stage-"));
  try {
    const stagedSpecPath = join(staging, "openapi.json");
    const stagedGeneratedDir = join(staging, "generated");
    await writeFile(stagedSpecPath, validated.openapiRaw, "utf8");
    await mkdir(stagedGeneratedDir, { recursive: true });

    if (pathCount > 0) {
      const config = await defineConfig({
        input: stagedSpecPath,
        output: { path: stagedGeneratedDir, clean: true },
        plugins: [
          "@hey-api/typescript",
          "@hey-api/client-fetch",
          "@hey-api/sdk",
          "@tanstack/react-query",
        ],
      });
      await createClient(config);
      await writeFile(
        join(stagedGeneratedDir, "client.gen.ts"),
        'export { client } from "@agoodway/goodbase-api-client";\n',
        "utf8",
      );
      await generateWeb(validated.openapi, stagedGeneratedDir);
    }

    const accountMatchers = generateAccountMatchers(validated.openapi);
    await writeFile(
      join(stagedGeneratedDir, "account-scope.gen.ts"),
      accountMatchers,
      "utf8",
    );

    const indexLines = [
      "// Generated from plugin OpenAPI contract; do not edit.",
      'import { registerNoAccountRoutes } from "@agoodway/goodbase-api-client";',
      'import { noAccountRoutes } from "./account-scope.gen";',
      "registerNoAccountRoutes(noAccountRoutes);",
      'export { noAccountRoutes } from "./account-scope.gen";',
    ];
    if (pathCount > 0) {
      indexLines.push('export * from "./index";');
    }
    await writeFile(
      join(stagedGeneratedDir, "plugin.gen.ts"),
      `${indexLines.join("\n")}\n`,
      "utf8",
    );

    const pluginMeta = `${JSON.stringify(
      {
        id: validated.manifest.id,
        slug,
        version: validated.manifest.version,
        digest: validated.manifest.digest,
      },
      null,
      2,
    )}\n`;

    // Swap generated directory atomically without touching other plugins or src/app/api.
    await mkdir(pluginDir, { recursive: true });
    await writeFile(
      join(pluginDir, "openapi.json"),
      validated.openapiRaw,
      "utf8",
    );
    await writeFile(join(pluginDir, "plugin.json"), pluginMeta, "utf8");
    const targetGeneratedDir = join(pluginDir, "generated");
    await rm(targetGeneratedDir, { recursive: true, force: true });
    await cp(stagedGeneratedDir, targetGeneratedDir, { recursive: true });

    return {
      id: validated.manifest.id,
      slug,
      version: validated.manifest.version,
      pathCount,
    };
  } finally {
    await rm(staging, { recursive: true, force: true });
  }
}

export async function removeWebPlugin(
  pluginId: string,
  clientRoot: string,
): Promise<string> {
  const slug = pluginSlug(pluginId);
  const pluginDir = join(resolve(clientRoot), "src", "plugins", slug);
  await rm(pluginDir, { recursive: true, force: true });
  return slug;
}
