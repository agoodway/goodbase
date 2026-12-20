import { expect, test } from "bun:test";
import {
  cpSync,
  mkdtempSync,
  readFileSync,
  readdirSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";

const root = resolve(import.meta.dir, "../..");
const vendor = "app/apps/goodbase_web/assets/js/vendor/webmcp";
const modules = ["host.mjs", "index.mjs", "registry.mjs"];

test("Phoenix ships exactly the canonical WebMCP runtime bytes", () => {
  expect(readdirSync(join(root, vendor)).sort()).toEqual(modules);
  for (const file of modules) {
    expect(readFileSync(join(root, vendor, file))).toEqual(
      readFileSync(join(import.meta.dir, "src", file)),
    );
  }
});

test("the Phoenix entry point works outside the workspace", async () => {
  const dir = mkdtempSync(join(tmpdir(), "webmcp-"));
  try {
    cpSync(join(root, vendor), dir, { recursive: true });
    const runtime = await import(join(dir, "index.mjs"));
    expect(runtime.browserHost()).toBeNull();
    runtime.createRegistry(null).dispose();
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("sync --check detects missing, changed and obsolete files", () => {
  const dir = mkdtempSync(join(tmpdir(), "webmcp-sync-"));
  try {
    const script = "scripts/webmcp/sync";
    for (const path of [script, "packages/webmcp/src"]) {
      cpSync(join(root, path), join(dir, path), { recursive: true });
    }
    const run = (...args: string[]) =>
      Bun.spawnSync(["bash", script, ...args], { cwd: dir }).exitCode;

    expect(run("--check")).toBe(1);
    expect(run()).toBe(0);
    expect(run("--check")).toBe(0);
    writeFileSync(join(dir, vendor, "host.mjs"), "changed");
    expect(run("--check")).toBe(1);
    expect(run()).toBe(0);
    expect(run("--check")).toBe(0);
    writeFileSync(join(dir, vendor, "obsolete.mjs"), "");
    expect(run("--check")).toBe(1);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});
