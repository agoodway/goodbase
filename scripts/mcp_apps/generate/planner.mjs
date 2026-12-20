import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { once } from "node:events";
import { readFileSync, realpathSync, writeFileSync } from "node:fs";
import { createRequire } from "node:module";
import { createInterface } from "node:readline";

const [, , playwright, results] = process.argv;
const { chromium } = createRequire(realpathSync(playwright))("playwright");
const { accountA, updatedA } = JSON.parse(readFileSync(results, "utf8"));
writeFileSync("fixture.json", JSON.stringify({ results: [accountA, updatedA] }));

const browser = await chromium.launch({
  executablePath: process.env.CHROMIUM || undefined,
});
const host = spawn("bun", ["preview/index.ts", "--fixture", "fixture.json"], {
  stdio: ["ignore", "pipe", "inherit"],
});
const exited = once(host, "exit");
try {
  const output = createInterface({ input: host.stdout });
  const [line] = await once(output, "line", {
    signal: AbortSignal.timeout(10000),
  });
  assert.match(line, /^MCP Apps preview: http:\/\/127\.0\.0\.1:\d+\/$/);
  const page = await browser.newPage();
  page.setDefaultTimeout(10000);
  // The host forwards only the tool name over HTTP. Check arguments at the bridge.
  await page.addInitScript(() => {
    if (window !== top) return;
    window.calls = [];
    window.addEventListener("message", ({ data }) => {
      if (data?.method !== "tools/call") return;
      const { name, arguments: args } = data.params;
      window.calls.push({ name, arguments: args });
    });
  });
  await page.goto(line.split(" ").at(-1));
  const app = page.frameLocator("iframe").frameLocator("iframe");
  const original = app.getByRole("button", { name: "Pack samples" });
  const added = app.getByRole("button", { name: "Call Lee" });
  await original.waitFor();
  assert.equal(await added.count(), 0);
  assert.deepEqual(await page.evaluate(() => window.calls), []);

  await app.getByRole("button", { name: "Refresh" }).click();
  await added.waitFor();
  assert.ok(await original.isVisible());
  assert.deepEqual(await page.evaluate(() => window.calls), [
    { name: "open_list", arguments: {} },
  ]);
  console.log("Planner: one open_list({}) refresh added Call Lee.");
} finally {
  host.kill();
  await Promise.all([exited, browser.close()]);
}
