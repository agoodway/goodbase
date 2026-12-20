import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { once } from "node:events";
import { readFileSync } from "node:fs";
import { createInterface } from "node:readline";
import { Client } from "@modelcontextprotocol/sdk/client/index.js";
import { StreamableHTTPClientTransport } from "@modelcontextprotocol/sdk/client/streamableHttp.js";
import { chromium } from "playwright-core";

const fixture = (name) =>
  JSON.parse(readFileSync(`${process.env.FIXTURES}/${name}.json`, "utf8"));
const { accountA, accountB, updatedA } = fixture("results");
const { capabilities, protocolVersions } = fixture("clients");
const { tool, uri } = JSON.parse(readFileSync("view.json", "utf8"));
const input = createInterface({ input: process.stdin });
const [a, b] = JSON.parse((await once(input, "line"))[0]);

async function command(name) {
  console.log(name);
  assert.deepEqual(await once(input, "line"), ["ok"]);
}

async function session({ endpoint, token }, capabilities, check) {
  const transport = new StreamableHTTPClientTransport(new URL(endpoint), {
    requestInit: {
      headers: { Authorization: `Bearer ${token}` },
      redirect: "error",
    },
  });
  const client = new Client(
    { name: "Notebook check", version: "1" },
    { capabilities },
  );
  await client.connect(transport);
  try {
    assert.equal(transport.protocolVersion, protocolVersions.legacy);
    assert.ok(transport.sessionId);
    await check(client);
  } finally {
    await transport.terminateSession();
    await client.close();
  }
}

async function checkText(account, expected) {
  await session(account, capabilities.text, async (client) => {
    const board = (await client.listTools()).tools.find(
      (entry) => entry.name === tool,
    );
    assert.ok(board);
    assert.equal(board._meta?.ui, undefined);
    const result = await client.callTool({ name: tool, arguments: {} });
    assert.deepEqual(result.structuredContent, expected.structuredContent);
    assert.deepEqual(
      JSON.parse(result.content[0].text),
      expected.structuredContent,
    );
    console.error("Text:", result.content[0].text);
  });
}

async function checkBoard(page, expected) {
  const board = page.frameLocator("iframe").frameLocator("iframe");
  const { notes } = expected.structuredContent;
  await board
    .getByRole("heading", { name: `Notes / ${notes.length}`, exact: true })
    .waitFor();
  assert.deepEqual(
    await board.locator("li button").allTextContents(),
    notes.map(({ id, title }) => id + title),
  );
  console.error("Browser:", notes);
  return board;
}

async function preview(browser, { endpoint, token }, expected, edit) {
  const page = await browser.newPage();
  page.setDefaultTimeout(10_000);
  const host = spawn("bun", ["preview/index.ts", "--endpoint", endpoint], {
    env: { ...process.env, MCP_TOKEN: token },
    stdio: ["ignore", "pipe", "inherit"],
  });
  const exited = once(host, "exit");
  const output = createInterface({ input: host.stdout });
  try {
    const [line] = await Promise.race([once(output, "line"), exited]);
    assert.match(line, /^MCP Apps preview: http:\/\/127\.0\.0\.1:\d+\/$/);
    await page.goto(line.split(" ").at(-1));
    await page.getByText(`Authenticated / ${tool}`, { exact: true }).waitFor();
    const board = await checkBoard(page, expected);
    if (edit) {
      await command("edit");
      await board.getByRole("button", { name: "Refresh" }).click();
      await checkBoard(page, updatedA);
      await command("restart");
      await page.reload();
      await page
        .getByText(`Authenticated / ${tool}`, { exact: true })
        .waitFor();
      await checkBoard(page, updatedA);
      console.error("Browser: reloaded after MCP runtime restart");
    }
    await page.getByRole("button", { name: "Close" }).click();
    await page.getByText(/Preview closed/).waitFor();
  } finally {
    host.kill();
    await Promise.all([exited, page.close()]);
  }
}

const browser = await chromium.launch({ executablePath: process.env.CHROMIUM });
try {
  await checkText(a, accountA);
  await preview(browser, a, accountA, true);
  await preview(browser, b, accountB, false);
  await checkText(a, updatedA);
  await checkText(b, accountB);
  await session(a, capabilities.apps, async (client) => {
    const listed = async () =>
      (await client.listResources()).resources.some(
        (entry) => entry.uri === uri,
      );
    assert.equal(await listed(), true);
    await command("revoke");
    await assert.rejects(client.readResource({ uri }), { code: -32003 });
    assert.equal(await listed(), false);
    const result = await client.callTool({ name: tool, arguments: {} });
    assert.deepEqual(result.structuredContent, updatedA.structuredContent);
    console.error(
      `Legacy ${protocolVersions.legacy}: view denied after revocation, tool still readable`,
    );
  });
} finally {
  input.close();
  await browser.close();
}
