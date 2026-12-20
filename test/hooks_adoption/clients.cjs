const assert = require("node:assert/strict");
const { spawnSync } = require("node:child_process");
const { join } = require("node:path");
const { createInterface } = require("node:readline");
const { chromium } = require("playwright");

const { SURFACE_TMP } = process.env;
const web = join(SURFACE_TMP, "spa/clients/web");
const id = "acme.loyalty";
const read = ["read", id, "balance"];
const adjust = ["run", id, "adjust", "--body", "-"];
const update = ["update", id, "--body", "-"];
const path = (slug) => `/accounts/${slug}/plugins/${id}/points`;
const lines = createInterface({ input: process.stdin });
const messages = lines[Symbol.asyncIterator]();

async function exercise(browser, { url, tokens, a, b, old }) {
  function cli(account, args, body, error) {
    const result = spawnSync(
      join(SURFACE_TMP, "cli/debug/goodbase"),
      ["plugins", ...args, "--json"],
      {
        encoding: "utf8",
        timeout: 10000,
        input: JSON.stringify(body),
        env: {
          HOME: SURFACE_TMP,
          GOODBASE_ACCOUNT: account,
          GOODBASE_URL: url,
          GOODBASE_API_KEY: tokens.access_token,
        },
      },
    );
    assert.equal(result.status, error ? 1 : 0, result.stderr);
    if (error) {
      assert.match(result.stderr, new RegExp(`Error: ${error} `));
      assert.equal(result.stdout, "");
      return;
    }
    return JSON.parse(result.stdout);
  }

  const pending = { generation: old, input: { points: 32 } };
  assert.equal(cli(a, ["list"]).data[0].pages[0].label, "Points");
  assert.deepEqual(cli(a, read), { generation: old, data: { points: 10 } });
  assert.deepEqual(cli(b, ["list"]).data, []);
  cli(b, read, undefined, 404);
  cli(b, adjust, pending, 404);
  const { installed, revision } = cli(b, ["inspect", id]).data;
  assert.equal(revision, 0);
  const config = {
    contract_id: installed.contract_id,
    settings_version: installed.settings_version,
    capabilities: ["balance", "adjust"],
    settings: {},
    secret_refs: {},
  };

  const page = await browser.newPage();
  page.setDefaultTimeout(7000);
  const errors = [];
  page.on("pageerror", (e) => errors.push(e.message));
  await page.addInitScript((t) => {
    window.fixtureTokens = t;
  }, tokens);
  await page.route("**/*", (route) => {
    const target = new URL(route.request().url());
    if (target.origin !== url) return route.abort();
    if (target.pathname.startsWith("/api/")) return route.continue();
    if (target.pathname.startsWith("/assets/"))
      return route.fulfill({ path: join(web, "dist", target.pathname) });
    if (route.request().isNavigationRequest())
      return route.fulfill({ path: join(web, "dist/index.html") });
    return route.abort();
  });
  const form = page.getByRole("spinbutton", { name: "Points" });
  const button = page.getByRole("button", { name: "Adjust", exact: true });
  const balance = page.getByText("10", { exact: true });
  const link = (slug) => page.locator(`a[href="${path(slug)}"]`);
  const writes = [];
  page.on("request", (r) => {
    if (r.url().endsWith("/actions/adjust")) writes.push(r.postDataJSON());
  });
  async function submit(points, status) {
    await form.fill(String(points));
    await page.keyboard.press("Tab");
    assert(await button.evaluate((el) => el === document.activeElement));
    const response = page.waitForResponse((r) =>
      r.url().endsWith("/actions/adjust"),
    );
    await page.keyboard.press("Enter");
    assert.equal((await response).status(), status);
    await page
      .getByText(status === 200 ? "Action completed." : "Action unavailable.", {
        exact: status === 200,
      })
      .waitFor();
    await balance.waitFor();
  }

  await page.goto(url + path(b));
  await page.getByText("This page is unavailable for this account.").waitFor();
  assert.equal(await link(b).count(), 0);
  assert.equal(await form.count(), 0);
  await page.goto(url + `/accounts/${a}/`);
  const points = page.getByRole("link", { name: "Points", exact: true });
  await points.click();
  await page.waitForURL(url + path(a));
  await balance.waitFor();
  let fresh;
  await page.route(
    "**/actions/adjust",
    async (route) => {
      assert.equal(route.request().postDataJSON().generation, old);
      assert.equal(
        cli(a, update, { change: "disable", revision: 1 }).data.enabled,
        false,
      );
      assert.deepEqual(cli(a, ["list"]).data, []);
      fresh = cli(a, update, { change: "enable", revision: 2, config }).data
        .generation;
      assert.notEqual(fresh, old);
      await route.continue();
    },
    { times: 1 },
  );
  await submit(33, 409);
  cli(a, adjust, pending, 409);
  assert.equal(cli(a, read).generation, fresh);
  console.log("rotated");
  assert.equal((await messages.next()).value, "fresh");
  assert.deepEqual(
    cli(a, adjust, { generation: fresh, input: { points: 42 } }).data,
    { points: 42 },
  );
  await page.setViewportSize({ width: 400, height: 800 });
  await page.emulateMedia({ colorScheme: "dark" });
  await submit(43, 200);
  console.log("written");
  assert.equal((await messages.next()).value, "revoked");
  assert.deepEqual(cli(a, ["list"]).data[0].actions, []);
  cli(a, adjust, { generation: fresh, input: { points: 51 } }, 403);
  await submit(52, 403);
  assert.equal(await form.count(), 0);
  assert.deepEqual(
    writes,
    [33, 43, 52].map((points, i) => ({
      generation: i ? fresh : old,
      input: { points },
    })),
  );
  assert.deepEqual(cli(b, ["list"]).data, []);
  assert.equal(
    cli(b, update, { change: "enable", revision, config }).data.enabled,
    true,
  );
  assert.equal(cli(b, ["list"]).data[0].id, id);
  assert.deepEqual(errors, []);
}

async function main() {
  const params = JSON.parse((await messages.next()).value);
  const browser = await chromium.launch();
  try {
    await exercise(browser, params);
  } finally {
    await browser.close();
    lines.close();
  }
}
main().catch((e) => {
  console.error(e);
  process.exit(1);
});
