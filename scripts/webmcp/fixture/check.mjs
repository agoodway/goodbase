import assert from "node:assert/strict";
import { realpathSync } from "node:fs";
import { createRequire } from "node:module";

const { chromium } = createRequire(realpathSync(process.env.PLAYWRIGHT_CLI))(
  "playwright",
);
const browser = await chromium.launch({ executablePath: process.env.CHROMIUM });
const { url, a, b, email, password, slug, id } = JSON.parse(process.env.DEMO);

function record() {
  window.tools = new Map();
  window.registrations = 0;
  Object.defineProperty(window, "toolManager", {
    configurable: true,
    value:
      location.search === "?unsupported"
        ? undefined
        : {
            registerTool(tool, { signal }) {
              window.registrations++;
              if (tools.has(tool.name)) throw Error("duplicate");
              tools.set(tool.name, tool);
              signal.addEventListener("abort", () => tools.delete(tool.name));
            },
          },
  });
}

try {
  console.log("Recording host, Chromium", browser.version());
  const page = await browser.newPage();
  page.setDefaultTimeout(6000);
  const errors = [];
  page.on("pageerror", (error) => errors.push(error.name));
  const wait = (name) =>
    page.waitForFunction(
      (name) => [...tools.keys()].sort().join() === name,
      name,
    );
  const search = () =>
    page.evaluate(() =>
      tools
        .get("demo.search")
        .execute({ q: "Ada" }, { signal: new AbortController().signal }),
    );
  const click = async (button, status) => {
    await page.click(`#${button}`);
    await page.locator("#directory output").getByText(status).waitFor();
  };
  const discovery = async () => {
    const response = await page.request.get(
      `${url}/.well-known/oauth-protected-resource/accounts/${slug}/mcp`,
    );
    assert.equal(response.status(), 200);
    return response.json();
  };
  const metadata = await discovery();
  await page.goto(`${url}/users/log-in`);
  const csrf = await page
    .locator("meta[name=csrf-token]")
    .getAttribute("content");
  await page.request.post(`${url}/users/log-in`, {
    form: {
      _csrf_token: csrf,
      "user[email]": email,
      "user[password]": password,
    },
  });
  let lists = 0;
  page.on("websocket", (socket) =>
    socket.on("framesent", ({ payload }) => {
      if (payload.includes("webmcp:list")) lists++;
    }),
  );
  await page.addInitScript(record);
  await page.goto(`${url + a}?unsupported`);
  await page.waitForSelector(".phx-connected");
  await click("ping", "pong");
  assert.equal(lists, 0);
  console.log("Unsupported host and ordinary UI passed");
  await page.goto(url + a);
  await wait("demo.search");
  assert.deepEqual((await search()).data.items, [{ id, label: "Ada" }]);
  console.log("Discovery and account A passed");
  await page.evaluate(() => liveSocket.disconnect());
  await wait("");
  await page.evaluate(() => liveSocket.connect());
  await wait("demo.search");
  await page.evaluate(() => {
    window.old = tools.get("demo.search");
  });
  await page.click("#switch");
  await page.waitForURL(url + b);
  await page.waitForFunction(
    () => window.old && tools.get("demo.search") !== old,
  );
  await wait("demo.search");
  assert.deepEqual((await search()).data.items, []);
  assert.deepEqual(
    await page.evaluate(() =>
      old.execute({ q: "Ada" }, { signal: new AbortController().signal }),
    ),
    { ok: false, error: "cancelled" },
  );
  await page.click("#leave");
  await page.waitForSelector("#done");
  await wait("");
  console.log("Reconnect, switch and teardown passed");
  await page.goto(`${url}/dashboard/accounts/${slug}/settings-demo`);
  await wait("demo.search,demo.set_zone");
  const propose = () =>
    page.evaluate(() =>
      tools
        .get("demo.set_zone")
        .execute(
          { time_zone: "Asia/Tokyo" },
          { signal: new AbortController().signal },
        ),
    );
  assert.equal((await propose()).data.status, "pending_confirmation");
  await page
    .locator("#webmcp-review")
    .getByText("Asia/Tokyo", { exact: false })
    .waitFor();
  await page.click("#webmcp-cancel");
  await page.waitForSelector("#webmcp-review", { state: "detached" });
  assert.equal((await propose()).data.status, "pending_confirmation");
  await page.click("#webmcp-review button[type=submit]");
  await page.getByText("Submitted", { exact: true }).waitFor();
  console.log(
    "Write preview, cancellation and confirmed form submission passed",
  );
  await page.route("**/assets/js/app.js*", (route) =>
    route.fulfill({
      path: process.argv[3],
      contentType: "application/javascript",
    }),
  );
  await page.goto(`${url}/dashboard/accounts/${slug}/local`);
  await wait("demo.filter,demo.search");
  assert.deepEqual((await search()).data.items, [{ id, label: "Ada" }]);
  for (const [q, expected] of [
    ["Ada", ["Ada"]],
    ["", ["Ada", "Grace"]],
  ]) {
    await page.evaluate(
      (q) =>
        tools
          .get("demo.filter")
          .execute({ q }, { signal: new AbortController().signal }),
      q,
    );
    assert.deepEqual(
      await page.locator("#names li:visible").allTextContents(),
      expected,
    );
  }
  await page.click("#leave");
  await page.waitForSelector("#done");
  await wait("");
  console.log("Local LiveView filter, reset and teardown passed");
  await page.goto(url + b);
  await wait("demo.search");
  await click("revoke", "revoked");
  assert.deepEqual(await search(), { ok: false, error: "unavailable" });
  await page.goto(url + a);
  await wait("demo.search");
  await click("disable", "disabled");
  assert.deepEqual(await search(), { ok: false, error: "unavailable" });
  const beforeReload = lists;
  await page.reload();
  await page.waitForSelector(".phx-connected");
  await click("ping", "pong");
  assert.equal(lists, beforeReload + 1);
  assert.equal(await page.evaluate(() => window.registrations), 0);
  await wait("");
  assert.deepEqual(await discovery(), metadata);
  console.log("Revocation, disablement, reload and OAuth discovery passed");
  await page.goto(`${url}/dashboard/accounts/${slug}/done`);
  await page.waitForSelector("#done");
  const requests = [];
  page.on("request", (request) => requests.push(request.method()));
  await page.addScriptTag({ path: process.argv[2] });
  await wait("demo.filter,demo.save");
  assert.deepEqual(await page.locator("#react-names li").allTextContents(), [
    "Ada",
    "Grace",
  ]);
  await page.evaluate(() =>
    tools
      .get("demo.filter")
      .execute({ q: "Ada" }, { signal: new AbortController().signal }),
  );
  await page.waitForFunction(
    () => document.querySelectorAll("#react-names li").length === 1,
  );
  assert.deepEqual(await page.locator("#react-names li").allTextContents(), [
    "Ada",
  ]);
  const save = () =>
    page.evaluate(() =>
      tools
        .get("demo.save")
        .execute({ q: "Ada" }, { signal: new AbortController().signal }),
    );
  page.once("dialog", (dialog) => dialog.dismiss());
  assert.deepEqual(await save(), { ok: false, error: "cancelled" });
  assert.equal(
    await page.evaluate(() => localStorage.getItem("demo.saved")),
    null,
  );
  page.once("dialog", (dialog) => dialog.accept());
  assert.equal((await save()).ok, true);
  const saved = await page.evaluate(() =>
    JSON.parse(localStorage.getItem("demo.saved")),
  );
  assert.equal(saved.q, "Ada");
  assert.match(saved.key, /^[a-f0-9-]{36}$/);
  console.log("React write cancellation and approval passed");
  await page.evaluate(() => dispatchEvent(new Event("pagehide")));
  await wait("");
  assert.deepEqual(requests, []);
  assert.deepEqual(errors, []);
  console.log("React filter and unmount passed");
} finally {
  await browser.close();
}
