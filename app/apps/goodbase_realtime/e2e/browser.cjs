const { chromium } = require("playwright-core");
const { createInterface } = require("node:readline");
const assert = require("node:assert/strict");

async function run(browser) {
  const input = createInterface({ input: process.stdin })[
    Symbol.asyncIterator
  ]();
  const { origin, ...fixture } = JSON.parse((await input.next()).value);
  const page = await browser.newPage();
  const hints = [];
  let mints = 0;
  let joins = 0;
  page.on("websocket", (ws) =>
    ws.on("framesent", ({ payload }) => {
      if (JSON.parse(payload)[3] === "phx_join") joins++;
    }),
  );
  page.on("pageerror", (e) => console.error(e.message));
  page.on("websocket", (ws) =>
    ws.on("framereceived", ({ payload }) => {
      const [, , topic, event, frame] = JSON.parse(payload);
      if (event === "invalidate") hints.push([topic, frame]);
    }),
  );
  let resume;
  await page.route("**/api/v1/socket_token", async (route) => {
    if (++mints === 2)
      await new Promise((resolve) => {
        resume = resolve;
        console.log("offline");
      });
    await route.continue();
  });
  await page.addInitScript(() => {
    window.WebSocket = class extends WebSocket {
      constructor(...args) {
        super(...args);
        window.transport = this;
      }
    };
  });
  await page.goto(origin);
  await page.addScriptTag({ path: process.env.RT_BUNDLE });
  await page.evaluate((f) => window.mount(f), fixture);
  async function expectViews(a, b) {
    await page.waitForFunction(
      ([a, b]) => {
        const views = [...document.querySelectorAll("output")];
        return views[0]?.textContent === a && views[1]?.textContent === b;
      },
      [a, b],
      { timeout: 10000 },
    );
  }
  await expectViews("live/0", "live/0");
  await page.waitForTimeout(400);
  console.log("joined");
  await expectViews("live/1", "live/0");
  const topic = "app:changes:" + fixture.accounts[0].slug + ":widgets";
  assert.deepEqual(hints, [[topic, { v: 1 }]]);
  await page.evaluate(() => window.transport.close());
  await input.next();
  resume();
  await expectViews("live/1", "live/1");
  assert.equal(mints, 2);
  assert.equal(hints.length, 1);
  console.log("rejoined");
  await input.next();
  await page.waitForFunction(
    () => document.querySelector("output").textContent === "live/0",
    null,
    { timeout: 71000 },
  );
  assert.equal(hints.length, 1);
  console.log("repaired");
  await expectViews("denied/", "live/1");
  await page.waitForTimeout(1200);
  assert.equal(joins, 4);
  assert.equal(mints, 2);
  assert.equal(hints.length, 1);
}

(async () => {
  const browser = await chromium.launch({
    executablePath: process.env.CHROMIUM,
  });
  try {
    await run(browser);
  } finally {
    await browser.close();
    process.stdin.destroy();
  }
})().catch((e) => {
  console.error(e);
  process.exitCode = 1;
  process.stdin.destroy();
});
