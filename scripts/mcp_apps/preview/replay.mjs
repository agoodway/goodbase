import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { once } from "node:events";
import { readFileSync, realpathSync, writeFileSync } from "node:fs";
import { createRequire } from "node:module";
import { createInterface } from "node:readline";

const [, , playwright, fixtures] = process.argv;
const { chromium } = createRequire(realpathSync(playwright))("playwright");
const read = (name) =>
  JSON.parse(readFileSync(`${fixtures}/${name}.json`, "utf8"));
const { tools, arguments: args } = read("board");
const { accountA, updatedA, error, empty } = read("results");
const { iframe } = read("clients");
const model = read("catalog").parity.tools.find(
  (t) => t.name === "model_summary",
);
const launch = tools.find((t) => t.name === "show_board");

async function replay(fixture, check, close = "button") {
  writeFileSync("fixture.json", JSON.stringify(fixture));
  const page = await browser.newPage({ deviceScaleFactor: 2 });
  page.setDefaultTimeout(5000);
  // Run the preview entry directly so shutdown reaches both loopback servers.
  const host = spawn(
    "bun",
    ["./preview/index.ts", "--fixture", "fixture.json"],
    {
      stdio: ["ignore", "pipe", "inherit"],
    },
  );
  const exited = once(host, "exit");
  const calls = [];
  const messages = [];
  const errors = [];
  try {
    const output = createInterface({ input: host.stdout });
    const [line] = await once(output, "line", {
      signal: AbortSignal.timeout(10000),
    });
    const url = new URL(line.replace(/^MCP Apps preview: /, ""));
    page.on("pageerror", (error) => errors.push(error.message));
    page.on("request", (request) => {
      if (request.url() === `${url}call`) calls.push(request.postData());
    });

    // The proxy sees both directions in order, including the final teardown reply.
    await page.exposeFunction("observeRpc", (message) => {
      messages.push(message);
    });
    await page.addInitScript(() => {
      if (window === top || location.protocol !== "http:") return;
      window.addEventListener("message", ({ data }) => {
        if (
          data?.jsonrpc === "2.0" &&
          data.method !== "ui/notifications/sandbox-resource-ready"
        ) {
          window.observeRpc(data);
        }
      });
    });
    await page.goto(url.href);
    const sandbox = page.locator("iframe");
    const app = sandbox.contentFrame().frameLocator("iframe");
    await app
      .getByRole("button", { name: accountA.structuredContent.notes[0].title })
      .waitFor();
    const handshake = messages.filter(
      (m) => m.method && m.method !== "ui/notifications/size-changed",
    );
    assert.deepEqual(
      handshake.map((m) => m.method),
      [
        iframe.initialize.method,
        iframe.initialized.method,
        "ui/notifications/tool-input",
        "ui/notifications/tool-result",
      ],
    );
    assert.equal(
      handshake[0].params.protocolVersion,
      iframe.initialize.params.protocolVersion,
    );
    assert.deepEqual(
      handshake[0].params.appCapabilities.availableDisplayModes,
      ["inline", "fullscreen"],
    );
    assert.deepEqual(handshake[2].params.arguments, args);
    assert.deepEqual(handshake[3].params, accountA);
    assert.deepEqual(calls, []);
    await check({ app, page, sandbox, calls, url, messages });
    assert.equal(
      messages.filter((m) => m.method === iframe.initialize.method).length,
      1,
    );

    if (close === "pagehide") {
      await page.evaluate(() => {
        window.dispatchEvent(new PageTransitionEvent("pagehide"));
      });
    } else {
      await page.getByRole("button", { name: "Close" }).click();
    }
    await page.getByText("Preview closed.", { exact: false }).waitFor();
    assert.equal(await sandbox.count(), 0);
    const teardown = messages.filter(
      (m) => m.method === "ui/resource-teardown",
    );
    assert.equal(teardown.length, 1);
    assert.deepEqual(messages.at(-1), {
      jsonrpc: "2.0",
      id: teardown[0].id,
      result: {},
    });
    assert.deepEqual(errors, []);
  } finally {
    host.kill();
    await Promise.all([page.close(), exited]);
  }
}

async function checkCsp(app, url) {
  const main = app.locator("main");
  await main.evaluate((node, origin) => {
    document.addEventListener("securitypolicyviolation", (event) => {
      if (
        event.disposition === "enforce" &&
        event.blockedURI.startsWith(origin)
      ) {
        node.setAttribute(`data-blocked-${event.effectiveDirective}`, "");
      }
    });
    new Image().src = `${origin}/undeclared.png`;
    fetch(`${origin}/undeclared`).catch(() => {});
  }, url.origin);
  await app
    .locator("main[data-blocked-img-src][data-blocked-connect-src]")
    .waitFor();
}

async function call(app, name) {
  return app.locator("main").evaluate((_, name) => {
    const id = crypto.randomUUID();
    return new Promise((resolve, reject) => {
      const timeout = setTimeout(
        () => reject(new Error(`No reply to ${name}`)),
        5000,
      );
      function receive({ data }) {
        if (data?.id !== id) return;
        clearTimeout(timeout);
        window.removeEventListener("message", receive);
        resolve(data);
      }
      window.addEventListener("message", receive);
      parent.postMessage(
        {
          jsonrpc: "2.0",
          id,
          method: "tools/call",
          params: { name, arguments: {} },
        },
        "*",
      );
    });
  }, name);
}

async function checkWidth(page, app, sandbox) {
  await page.locator("iframe[height]").waitFor();
  const original = await sandbox.evaluate((frame) => frame.clientHeight);
  // A scaled app can report a narrower viewport. Only its height should be applied.
  await app.locator("main").evaluate((_, height) => {
    parent.postMessage(
      {
        jsonrpc: "2.0",
        method: "ui/notifications/size-changed",
        params: { width: innerWidth / 2, height },
      },
      "*",
    );
  }, original + 1);
  await page.waitForFunction(
    (h) => document.querySelector("iframe").clientHeight === h,
    original + 1,
  );
  const widths = [];
  for (const width of [760, 390, 760]) {
    await page.setViewportSize({ width, height: 720 });
    const available = await page
      .locator("header")
      .evaluate((header) => header.clientWidth);
    await app
      .locator("main")
      .evaluate(
        () =>
          new Promise((resolve) =>
            requestAnimationFrame(() => requestAnimationFrame(resolve)),
          ),
      );
    const actual = await sandbox.evaluate((frame) => frame.clientWidth);
    assert.equal(actual, available);
    widths.push(actual);
  }
  assert.ok(widths[1] < widths[0] && widths[0] === widths[2]);
  console.log(`Host widths at DPR 2: ${widths.join(" → ")}`);
}

async function checkStartup(url) {
  const page = await browser.newPage();
  page.setDefaultTimeout(5000);
  try {
    await page.clock.install();
    await page.route(
      "**/open",
      async (route) => {
        const response = await route.fetch();
        const view = await response.json();
        await route.fulfill({
          response,
          json: { ...view, html: "<main></main>" },
        });
      },
      { times: 2 },
    );
    const close = page.getByRole("button", { name: "Close" });
    const sandbox = page.locator("iframe");
    await page.goto(url.href);
    await sandbox
      .contentFrame()
      .frameLocator("iframe")
      .locator("main")
      .waitFor({ state: "attached" });
    await page.clock.fastForward(15_000);
    await page.getByText(/view did not start.*reload/).waitFor();
    assert.ok(await close.isDisabled());
    assert.equal(await sandbox.count(), 0);

    await page.reload();
    await sandbox.waitFor();
    await close.click();
    await page.clock.fastForward(15_000);
    await page.getByText(/Preview closed/).waitFor();
    assert.equal(await sandbox.count(), 0);

    await page.reload();
    await page.getByText(/Fixture \/ show_board/).waitFor();
    await page.clock.fastForward(15_000);
    assert.ok(await close.isEnabled());
    await close.click();
    await page.getByText(/Preview closed/).waitFor();
    console.log(
      "A silent view timed out. Early close and a healthy reload both survived the deadline.",
    );
  } finally {
    await page.close();
  }
}

async function board({ app, page, sandbox, calls, url, messages }) {
  assert.equal(
    await page.locator("code").innerText(),
    "show_board, model_summary",
  );
  assert.equal(await app.locator("main").evaluate(() => window.origin), "null");
  await checkCsp(app, url);
  assert.match((await call(app, model.name)).error.message, /Tool unavailable/);
  assert.deepEqual(calls, []);
  console.log(
    "Initialized before input and result; sandbox blocked undeclared image, fetch and model-only call.",
  );
  await checkWidth(page, app, sandbox);

  for (const name of ["pagehide", "pageshow"]) {
    for (const frame of page.frames()) {
      await frame.evaluate((name) => {
        window.dispatchEvent(
          new PageTransitionEvent(name, { persisted: true }),
        );
      }, name);
    }
  }
  assert.ok(await page.getByRole("button", { name: "Close" }).isEnabled());
  const refresh = app.getByRole("button", { name: "Refresh" });
  const original = await sandbox.evaluate((frame) => frame.clientHeight);
  await refresh.click();
  const added = app.getByRole("button", {
    name: updatedA.structuredContent.notes[1].title,
  });
  await added.waitFor();
  assert.equal(await app.getByRole("status").innerText(), "Refreshed 2 notes.");
  await page.waitForFunction(
    (h) => document.querySelector("iframe").clientHeight > h,
    original,
  );
  assert.deepEqual(calls, [launch.name]);
  await refresh.click();
  await app.getByText(/Showing previous notes/).waitFor();
  assert.ok(await added.isVisible());
  assert.deepEqual(calls, [launch.name, launch.name]);
  await refresh.click();
  await app
    .getByRole("status")
    .filter({ hasText: "Refreshed. No notes yet." })
    .waitFor();
  assert.equal(await app.locator("li").count(), 0);
  await page.waitForFunction(
    (h) => document.querySelector("iframe").clientHeight <= h,
    original,
  );
  assert.deepEqual(calls, [launch.name, launch.name, launch.name]);
  assert.equal(
    messages.filter((m) => m.method === iframe.initialize.method).length,
    1,
  );
  assert.deepEqual((await call(app, "refresh_board")).result, empty);
  assert.equal(calls.at(-1), "refresh_board");
  await checkStartup(url);
  console.log(
    "Preview and board resumed with one connection. Refresh announced the count and empty state, keeping prior notes on error.",
  );
}

async function openInCappedPreview({ app, page, calls }) {
  await page.setViewportSize({ width: 390, height: 600 });
  await app.getByRole("button", { name: "Refresh" }).press("Enter");
  // The preview caps the iframe at 75vh without sending a host height.
  await page.waitForFunction(
    () => document.querySelector("iframe").clientHeight === 450,
  );
  const last = app.getByRole("button", { name: /Ab9x/ });
  await app.getByRole("button", { name: /Note 20/ }).focus();
  await page.keyboard.press("Tab");
  assert.ok(await last.evaluate((row) => row.matches(":focus") && scrollY > 0));
  await page.keyboard.press("Enter");
  const { top, height } = await app
    .locator("h2:focus")
    .evaluate((title) => title.getBoundingClientRect().toJSON());
  assert.ok(height > 450, "Expected a scrolling detail");
  assert.ok(top >= 0 && top < 450, `Focused title starts at ${top}px`);
  await page.keyboard.press("Escape");
  assert.ok(await last.evaluate((row) => row.matches(":focus")));
  assert.deepEqual(calls, [launch.name]);
  console.log(`Focused title starts at ${top}px in the 75vh preview.`);
}

async function refreshWhileReading({ app, page, sandbox }) {
  await page.setViewportSize({ width: 390, height: 600 });
  await sandbox.evaluate((frame) => {
    frame.contentWindow.postMessage(
      {
        jsonrpc: "2.0",
        method: "ui/notifications/host-context-changed",
        params: { containerDimensions: { maxHeight: 192 } },
      },
      "*",
    );
  });
  const refresh = app.getByRole("button", { name: "Refresh" });
  const status = app.getByRole("status");
  const focused = (control) =>
    control.evaluate((node) => node.matches(":focus"));
  const openDuringRefresh = async () => {
    await page.route(
      "**/call",
      async (route) => {
        await page.keyboard.press("Tab");
        await page.keyboard.press("Enter");
        await app.getByRole("heading", { name: "Pack samples" }).waitFor();
        await route.continue();
      },
      { times: 1 },
    );
    await refresh.press("Enter");
    await status.filter({ hasText: "Refreshed" }).waitFor();
  };

  await openDuringRefresh();
  assert.ok(
    await focused(app.getByRole("heading", { name: "Pack samples" })),
    "refresh lost focus in the open note",
  );
  await page.keyboard.press("Escape");
  assert.ok(await focused(app.getByRole("button", { name: "Pack samples" })));
  await page.locator('iframe[height="192"]').waitFor();
  const row = app.getByRole("button", { name: /Ab9x/ });
  await row.press("Enter");
  const title = app.getByRole("heading", { level: 2 });
  assert.ok(await focused(title));
  assert.match(await app.locator("h1").innerText(), /Ab9x$/);
  assert.ok(
    await title.evaluate((node) => {
      const rect = node.getBoundingClientRect();
      const viewport = node.parentElement.getBoundingClientRect();
      return (
        rect.top >= viewport.top &&
        rect.top < viewport.bottom &&
        rect.bottom > viewport.bottom
      );
    }),
    "detail scrolled past the start of the title",
  );
  await page.keyboard.press("Tab");
  assert.ok(await focused(app.getByRole("button", { name: "All notes" })));
  await page.keyboard.press("Enter");
  assert.ok(await focused(row), "All notes lost the originating row");
  await refresh.click();
  await app.getByText(/Showing previous notes/).waitFor();
  assert.ok(await focused(refresh));
  assert.ok(
    await status.evaluate((node) => {
      const rect = node.getBoundingClientRect();
      return rect.top >= 0 && rect.bottom <= innerHeight;
    }),
    "refresh error is outside the bounded view",
  );
  await openDuringRefresh();
  await app.getByText("No notes yet.").waitFor();
  assert.ok(await focused(refresh), "removed note stranded keyboard focus");
  console.log(
    "Keyboard focus survived refresh and removal; failure visible at 192px.",
  );
}

const browser = await chromium.launch({
  executablePath: process.env.VERIFY_CHROMIUM || undefined,
  args: ["--force-device-scale-factor=2"],
});
try {
  await replay(
    { tools: [...tools, model], results: [accountA, updatedA, error, empty] },
    board,
    "pagehide",
  );
  const long = {
    ...accountA,
    structuredContent: {
      notes: [
        ...accountA.structuredContent.notes,
        ...Array.from({ length: 19 }, (_, i) => ({
          id: `n${i + 2}`,
          title: `Note ${i + 2}`,
        })),
        { id: "Ab9x", title: "Confirm delivery details. ".repeat(40) },
      ],
    },
  };
  await replay({ tools, results: [accountA, long] }, openInCappedPreview);
  await replay(
    { tools, results: [accountA, long, error, empty] },
    refreshWhileReading,
  );
  const modelOnly = {
    ...launch,
    _meta: { ui: { ...launch._meta.ui, visibility: ["model"] } },
  };
  const helper = tools.find((t) => t.name === "refresh_board");
  for (const catalog of [[modelOnly], [modelOnly, helper]]) {
    await replay(
      { tools: catalog, results: [accountA] },
      async ({ app, calls, messages }) => {
        const init = messages.find((m) => m.result?.hostCapabilities);
        assert.equal(
          !!init.result.hostCapabilities.serverTools,
          catalog.includes(helper),
        );
        await app.getByText(/Ask in chat/).waitFor();
        assert.equal(
          await app.getByRole("button", { name: "Refresh" }).count(),
          0,
        );
        assert.match(
          (await call(app, launch.name)).error.message,
          /Tool unavailable/,
        );
        assert.deepEqual(calls, []);
      },
    );
  }
  console.log(
    "Model-only launchers used chat with and without an app helper. All previews acknowledged teardown.",
  );
} finally {
  await browser.close();
}
