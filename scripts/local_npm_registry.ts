#!/usr/bin/env bun
/**
 * Minimal local HTTP npm registry serving pre-packed tarballs for scoped
 * @agoodway/goodbase-* packages on 127.0.0.1 (no external Verdaccio required).
 *
 * Usage: bun scripts/local_npm_registry.ts <tarballs-dir> <port-file>
 */
import { createHash } from "node:crypto";
import { readdirSync } from "node:fs";
import { join } from "node:path";

const tarballsDir = Bun.argv[2];
const portFile = Bun.argv[3];
const requestedPort = Bun.argv[4] ? Number(Bun.argv[4]) : 0;
if (!tarballsDir || !portFile) {
  console.error("Usage: local_npm_registry.ts <tarballs-dir> <port-file> [port]");
  process.exit(2);
}

type PackedPkg = {
  manifest: Record<string, unknown>;
  name: string;
  version: string;
  filename: string;
  bytes: Uint8Array;
  shasum: string;
  integrity: string;
};

const packages = new Map<string, PackedPkg>();
const tarballs = new Map<string, Uint8Array>();

for (const entry of readdirSync(tarballsDir).sort()) {
  if (!entry.endsWith(".tgz")) continue;
  const fullPath = join(tarballsDir, entry);
  const bytes = new Uint8Array(await Bun.file(fullPath).arrayBuffer());
  const proc = Bun.spawnSync(["tar", "-xOf", fullPath, "package/package.json"]);
  if (proc.exitCode !== 0) {
    throw new Error(`Failed reading package.json from ${entry}`);
  }
  const manifest = JSON.parse(proc.stdout.toString());
  const name = String(manifest.name);
  const version = String(manifest.version);
  const shasum = createHash("sha1").update(bytes).digest("hex");
  const integrity = `sha512-${createHash("sha512").update(bytes).digest("base64")}`;

  packages.set(name, { manifest, name, version, filename: entry, bytes, shasum, integrity });
  tarballs.set(entry, bytes);
}

const server = Bun.serve({
  hostname: "127.0.0.1",
  port: requestedPort,
  fetch(req) {
    const url = new URL(req.url);
    const pathname = decodeURIComponent(url.pathname).replace(/^\/+/, "");

    if (pathname === "_health") {
      return Response.json({
        ok: true,
        packages: Array.from(packages.values()).map((p) => ({
          name: p.name,
          version: p.version,
          integrity: p.integrity,
        })),
      });
    }

    const tgzIdx = pathname.indexOf("/-/");
    if (tgzIdx !== -1) {
      const filename = pathname.slice(tgzIdx + 3);
      const data = tarballs.get(filename);
      if (data) {
        return new Response(data, {
          headers: { "content-type": "application/octet-stream" },
        });
      }
      return new Response("Not Found", { status: 404 });
    }

    const pkg = packages.get(pathname);
    if (pkg) {
      const base = `http://127.0.0.1:${server.port}`;
      return Response.json({
        name: pkg.name,
        "dist-tags": { latest: pkg.version },
        versions: {
          [pkg.version]: {
            ...pkg.manifest,
            dist: {
              tarball: `${base}/${encodeURIComponent(pkg.name)}/-/${pkg.filename}`,
              shasum: pkg.shasum,
              integrity: pkg.integrity,
            },
          },
        },
      });
    }

    return new Response("Not Found", { status: 404 });
  },
});

await Bun.write(portFile, String(server.port));
console.log(`Local npm registry serving ${packages.size} packages on http://127.0.0.1:${server.port}`);
