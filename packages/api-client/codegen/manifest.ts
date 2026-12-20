import { createHash } from "node:crypto";
import { existsSync, readFileSync } from "node:fs";
import { basename, resolve } from "node:path";
import { z } from "zod";
import pkg from "../package.json";

export const CLIENT_CONTRACT_FORMAT_VERSION = 1;
export const CLIENT_CONTRACT_GENERATOR_VERSION = "1";
export const PLUGIN_CONTRACT_FORMAT_VERSION = 1;
export const INSTALLED_TS_SDK_VERSION: string = pkg.version;

const sha256Hex = z
  .string()
  .regex(/^[0-9a-f]{64}$/i, "expected 64-char sha256 hex");

const clientContractManifestSchema = z.strictObject({
  formatVersion: z.number().int(),
  backendRevision: z.string().min(1),
  sdkVersions: z.strictObject({
    typescript: z.string().min(1),
    swift: z.string().min(1),
    rust: z.string().min(1),
  }),
  generatorVersion: z.string().min(1),
  searchEnabled: z.boolean(),
  sha256: z.record(z.string().min(1), sha256Hex),
});

export type ClientContractManifest = z.infer<
  typeof clientContractManifestSchema
>;

const pluginContractManifestSchema = z.strictObject({
  formatVersion: z.number().int(),
  kind: z.literal("plugin-contract"),
  id: z.string().regex(/^[a-z][a-z0-9._-]*$/, "invalid plugin id"),
  version: z.string().min(1),
  digest: sha256Hex,
  openapi: z.string().min(1).default("openapi.json"),
});

export type PluginContractManifest = z.infer<
  typeof pluginContractManifestSchema
>;

export interface ValidatedClientContract {
  manifest: ClientContractManifest;
  openapi: Record<string, unknown>;
  openapiRaw: string;
  searchTypesRaw?: string;
}

export interface ValidatedPluginBundle {
  manifest: PluginContractManifest;
  openapi: Record<string, unknown>;
  openapiRaw: string;
}

export function sha256Bytes(data: Uint8Array | string): string {
  return createHash("sha256").update(data).digest("hex");
}

function safeFileInDir(dir: string, filename: string): string {
  if (
    !filename ||
    filename !== basename(filename) ||
    filename === "." ||
    filename === ".." ||
    filename.includes("/") ||
    filename.includes("\\")
  ) {
    throw new Error(`Invalid contract artifact filename: ${filename}`);
  }
  return resolve(dir, filename);
}

function parseSemver(version: string): {
  major: number;
  minor: number;
  patch: number;
} {
  const match =
    /^v?(\d+)\.(\d+)\.(\d+)(?:-[0-9A-Za-z.-]+)?(?:\+[0-9A-Za-z.-]+)?$/.exec(
      version.trim(),
    );
  if (!match) {
    throw new Error(`Invalid semver version: ${version}`);
  }
  return {
    major: Number(match[1]),
    minor: Number(match[2]),
    patch: Number(match[3]),
  };
}

export function isSdkVersionCompatible(
  required: string,
  installed: string,
): boolean {
  const req = parseSemver(required);
  const inst = parseSemver(installed);
  if (req.major !== inst.major) return false;
  if (req.major === 0) {
    return req.minor === inst.minor;
  }
  return true;
}

function parseOpenApiJson(raw: string, label: string): Record<string, unknown> {
  let parsed: unknown;
  try {
    parsed = JSON.parse(raw);
  } catch (error) {
    throw new Error(`Invalid JSON in ${label}: ${(error as Error).message}`);
  }
  if (
    !parsed ||
    typeof parsed !== "object" ||
    Array.isArray(parsed) ||
    !("paths" in parsed) ||
    !parsed.paths ||
    typeof parsed.paths !== "object"
  ) {
    throw new Error(
      `${label} is not a valid OpenAPI document (missing paths object)`,
    );
  }
  return parsed as Record<string, unknown>;
}

export function validateClientContract(
  contractDir: string,
  options: {
    target: "typescript" | "swift" | "rust";
    installedSdkVersion?: string;
    expectedGeneratorVersion?: string;
  },
): ValidatedClientContract {
  const root = resolve(contractDir);
  const manifestPath = resolve(root, "manifest.json");
  if (!existsSync(manifestPath)) {
    throw new Error(`Missing contract manifest: ${manifestPath}`);
  }

  let rawManifest: unknown;
  try {
    rawManifest = JSON.parse(readFileSync(manifestPath, "utf8"));
  } catch (error) {
    throw new Error(
      `Failed to parse ${manifestPath}: ${(error as Error).message}`,
    );
  }

  const parsed = clientContractManifestSchema.safeParse(rawManifest);
  if (!parsed.success) {
    throw new Error(`Invalid contract manifest: ${parsed.error.message}`);
  }
  const manifest = parsed.data;

  if (manifest.formatVersion !== CLIENT_CONTRACT_FORMAT_VERSION) {
    throw new Error(
      `Unsupported contract formatVersion ${manifest.formatVersion} (expected ${CLIENT_CONTRACT_FORMAT_VERSION})`,
    );
  }

  const expectedGenerator =
    options.expectedGeneratorVersion ?? CLIENT_CONTRACT_GENERATOR_VERSION;
  if (manifest.generatorVersion !== expectedGenerator) {
    throw new Error(
      `Incompatible contract generatorVersion "${manifest.generatorVersion}" (expected "${expectedGenerator}")`,
    );
  }

  const installedSdk = options.installedSdkVersion ?? INSTALLED_TS_SDK_VERSION;
  const requiredSdk = manifest.sdkVersions[options.target];
  if (!isSdkVersionCompatible(requiredSdk, installedSdk)) {
    throw new Error(
      `Incompatible ${options.target} SDK version: contract expects ${requiredSdk}, installed is ${installedSdk}`,
    );
  }

  if (!("openapi.app.json" in manifest.sha256)) {
    throw new Error(
      'Contract manifest sha256 is missing required entry "openapi.app.json"',
    );
  }

  const searchFilePath = resolve(root, "search.gen.ts");
  const searchFileExists = existsSync(searchFilePath);
  const searchInSha = "search.gen.ts" in manifest.sha256;

  if (manifest.searchEnabled) {
    if (!searchInSha) {
      throw new Error(
        'Contract manifest has searchEnabled=true but sha256 is missing "search.gen.ts"',
      );
    }
    if (!searchFileExists) {
      throw new Error(
        'Contract manifest has searchEnabled=true but "search.gen.ts" is missing',
      );
    }
  } else {
    if (searchInSha || searchFileExists) {
      throw new Error(
        'Contract manifest has searchEnabled=false but "search.gen.ts" is present',
      );
    }
  }

  const fileContents = new Map<string, string>();
  for (const [filename, expectedDigest] of Object.entries(manifest.sha256)) {
    const filePath = safeFileInDir(root, filename);
    if (!existsSync(filePath)) {
      throw new Error(
        `Missing contract artifact listed in manifest: ${filename}`,
      );
    }
    const bytes = readFileSync(filePath);
    const actualDigest = sha256Bytes(bytes);
    if (actualDigest.toLowerCase() !== expectedDigest.toLowerCase()) {
      throw new Error(
        `SHA-256 digest mismatch for ${filename}: expected ${expectedDigest}, got ${actualDigest}`,
      );
    }
    fileContents.set(filename, bytes.toString("utf8"));
  }

  const openapiRaw = fileContents.get("openapi.app.json");
  if (openapiRaw === undefined) {
    throw new Error(
      'Contract manifest sha256 is missing required entry "openapi.app.json"',
    );
  }
  const openapi = parseOpenApiJson(openapiRaw, "openapi.app.json");
  const searchTypesRaw = manifest.searchEnabled
    ? fileContents.get("search.gen.ts")
    : undefined;

  return { manifest, openapi, openapiRaw, searchTypesRaw };
}

export function validatePluginBundle(bundleDir: string): ValidatedPluginBundle {
  const root = resolve(bundleDir);
  const manifestPath = resolve(root, "manifest.json");
  if (!existsSync(manifestPath)) {
    throw new Error(`Missing plugin contract manifest: ${manifestPath}`);
  }

  let rawManifest: unknown;
  try {
    rawManifest = JSON.parse(readFileSync(manifestPath, "utf8"));
  } catch (error) {
    throw new Error(
      `Failed to parse ${manifestPath}: ${(error as Error).message}`,
    );
  }

  const parsed = pluginContractManifestSchema.safeParse(rawManifest);
  if (!parsed.success) {
    throw new Error(
      `Invalid plugin contract manifest: ${parsed.error.message}`,
    );
  }
  const manifest = parsed.data;

  if (manifest.formatVersion !== PLUGIN_CONTRACT_FORMAT_VERSION) {
    throw new Error(
      `Unsupported plugin contract formatVersion ${manifest.formatVersion} (expected ${PLUGIN_CONTRACT_FORMAT_VERSION})`,
    );
  }

  const openapiPath = safeFileInDir(root, manifest.openapi);
  if (!existsSync(openapiPath)) {
    throw new Error(`Missing plugin OpenAPI document: ${manifest.openapi}`);
  }

  const bytes = readFileSync(openapiPath);
  const actualDigest = sha256Bytes(bytes);
  if (actualDigest.toLowerCase() !== manifest.digest.toLowerCase()) {
    throw new Error(
      `Plugin "${manifest.id}" digest mismatch: expected ${manifest.digest}, got ${actualDigest}`,
    );
  }

  const openapiRaw = bytes.toString("utf8");
  const openapi = parseOpenApiJson(openapiRaw, manifest.openapi);
  return { manifest, openapi, openapiRaw };
}

export function pluginSlug(id: string): string {
  if (!/^[a-z][a-z0-9._-]*$/.test(id)) {
    throw new Error(`Invalid plugin id: ${id}`);
  }
  return id.replace(/[._]+/g, "-");
}

export function swiftPluginTargetName(id: string): string {
  const parts = pluginSlug(id)
    .split("-")
    .filter(Boolean)
    .map((part) => `${part.slice(0, 1).toUpperCase()}${part.slice(1)}`);
  return `${parts.join("")}PluginAPI`;
}
