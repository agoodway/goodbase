import assert from "node:assert/strict"
import {test} from "node:test"
import {Socket} from "../../../../deps/phoenix/priv/static/phoenix.mjs"
import {LiveSocket} from "../../../../deps/phoenix_live_view/priv/static/phoenix_live_view.esm.js"
import {connectOptions} from "../js/connect_options.mjs"

const key = "gb.example.tab"
const tag = Buffer.from("feff00112233445566778899aabbccdd", "hex").toString("base64url")
const base = Object.freeze({_csrf_token: "csrf", time_zone: "America/New_York", extension: "custom"})
const main = {hasAttribute: name => name === "data-phx-main"}

function page(value, marker = key) {
  const items = new Map([[key, value], ["other", "untouched"]])
  globalThis.document = {
    head: {querySelector: selector => selector === 'meta[name="gb-tab-tag"]' && marker ? {content: marker} : null},
    querySelectorAll: () => [],
  }
  globalThis.window = {
    location: {href: "https://example.test/"},
    addEventListener() {},
    sessionStorage: {
      getItem: name => items.get(name) ?? null,
      removeItem: name => items.delete(name),
    },
  }
  return items
}

test("without a valid head marker the original options pass through without storage access", () => {
  for (const marker of [null, "", "other", "gb.example.tab.extra"]) {
    page(tag, marker)
    Object.defineProperty(window, "sessionStorage", {get: () => assert.fail("storage accessed")})
    assert.deepEqual(connectOptions(base), {params: base})
  }
})

test("only canonical unpadded 128-bit base64url tags are accepted", () => {
  for (const value of ["", tag.slice(1), tag + "A", tag + "==", tag + "\n", "+" + tag.slice(1), tag.slice(0, 21) + "B"]) {
    const items = page(value)
    assert.deepEqual(connectOptions(base), {params: base})
    assert.equal(items.has(key), false)
  }
  for (const last of "AQgw") {
    const value = tag.slice(0, 21) + last
    page(value)
    assert.equal(connectOptions(base).params(main)._gb_tab, value)
  }
})

test("only the first main join gets the reserved param, even if storage is refilled", () => {
  const items = page(tag)
  const {params} = connectOptions({...base, _gb_tab: "stale"})
  assert.deepEqual([...items], [["other", "untouched"]])
  assert.deepEqual(connectOptions(base), {params: base})
  assert.deepEqual(params(), base)
  assert.deepEqual(params({hasAttribute: () => false}), base)
  assert.deepEqual(params(main), {...base, _gb_tab: tag})
  items.set(key, tag)
  assert.deepEqual(params(main), base)
  assert.deepEqual(params(), base)
  assert.equal(items.get(key), tag)
})

test("denied storage, read or removal never sends a tag or prevents LiveSocket construction", () => {
  const deny = () => { throw new Error("denied") }
  for (const failure of ["sessionStorage", "getItem", "removeItem"]) {
    page(tag)
    if (failure === "sessionStorage") Object.defineProperty(window, failure, {get: deny})
    else window.sessionStorage[failure] = deny
    const live = new LiveSocket("/live", Socket, connectOptions(base))
    assert.deepEqual(live.params(main), base)
  }
})

test("Phoenix rejoins the same LiveView without replaying the tag or putting it in a URL", t => {
  page(tag)
  const urls = []
  const joins = []
  let connection
  class Transport {
    constructor(url) {
      urls.push(url)
      connection = this
    }
    send(frame) {
      const [joinRef, ref, topic, event, payload] = JSON.parse(frame)
      assert.equal(event, "phx_join")
      joins.push(payload.params)
      this.onmessage({data: JSON.stringify([joinRef, ref, topic, "phx_reply", {status: "ok", response: {}}])})
    }
    close() { this.readyState = 3 }
  }

  const live = new LiveSocket("wss://example.test/live", Socket, {...connectOptions(base), transport: Transport})
  const socket = live.getSocket()
  t.after(() => live.disconnect())
  const view = live.newRootView({...main, id: "root", setAttribute() {}, getAttribute: () => null})
  view.channel.join()
  for (let attempt = 0; attempt < 2; attempt++) {
    socket.connect()
    connection.readyState = 1
    connection.onopen()
    live.disconnect()
  }

  assert.equal(urls.length, 2)
  for (const url of urls) {
    const params = new URL(url).searchParams
    params.delete("vsn")
    assert.deepEqual(Object.fromEntries(params), base)
  }
  assert.equal(joins.length, 2)
  for (const params of joins) {
    for (const [name, value] of Object.entries(base)) assert.equal(params[name], value)
  }
  assert.equal(joins[0]._gb_tab, tag)
  assert.equal("_gb_tab" in joins[1], false)
})
