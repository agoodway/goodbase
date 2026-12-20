import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import vm from "node:vm";

const html = readFileSync(process.argv[2], "utf8");
const [, name, script] = html.match(/<script data-phx-runtime-hook="([^"]+\.PageContext)"[^>]*>([\s\S]*?)<\/script>/);
const window = Object.assign(new EventTarget(), { location: new URL("http://localhost/") });
vm.runInNewContext(script, { window, document: { title: "Fixture" }, requestAnimationFrame: fn => fn() });
const events = [];
const hook = Object.assign(window[`phx_hook_${name}`](), {
  el: Object.assign(new EventTarget(), { dataset: { pageContextEvent: "page_context" }, querySelectorAll: () => [] }),
  pushEvent: (event, ctx) => events.push([event, ctx.path]),
});
hook.mounted();
window.location.pathname = "/support";
window.dispatchEvent(new Event("popstate"));
hook.destroyed();
window.location.pathname = "/gone";
window.dispatchEvent(new Event("popstate"));
assert.deepEqual(events, [["page_context", "/"], ["page_context", "/support"]]);
