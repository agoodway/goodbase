const assert = require("node:assert/strict")
const {spawnSync} = require("node:child_process")
const {randomBytes} = require("node:crypto")
const {once} = require("node:events")
const {createInterface} = require("node:readline")
const {setTimeout: delay} = require("node:timers/promises")
const {chromium, errors} = require("playwright")

const view = "GoodBaseWeb.AccountSettingsLive"
const {actions, select, save, zones} = require("./actions.cjs")
const tags = zones.map(() => randomBytes(16).toString("base64url"))

function client({instance, account, cookie}, operation = "observe") {
  return (args, expected = "ok") => {
    const command = ["runtime", operation, ...args, "--instance", instance, "--json"]
    const result = spawnSync(process.env.GOODBASE_RUNTIME_CLI, command, {
      env: {},
      encoding: "utf8",
      timeout: 5000,
      stdio: ["ignore", expected === "lost" ? "ignore" : "pipe", "pipe"],
    })
    if (result.error) throw result.error
    if (expected === "lost") return assert.equal(result.status, 0)
    for (const secret of [...tags, ...zones, account, cookie.value]) {
      assert(!(result.stdout + result.stderr).includes(secret), "private fixture value in CLI output")
    }
    const response = JSON.parse(result.stdout)
    assert.equal(result.status, expected === "ok" ? 0 : 1, JSON.stringify(response.error))
    if (expected !== "ok") return assert.equal(response.error.code, expected)
    assert.equal(response.runtime_id, instance)
    return response.data
  }
}

async function tab(context, {origin, path}, tag) {
  const page = await context.newPage()
  const joins = []
  page.on("websocket", socket => {
    assert(!socket.url().includes(tag))
    socket.on("framesent", ({payload}) => {
      const [, , topic, event, body] = JSON.parse(payload)
      if (event === "phx_join" && topic.startsWith("lv:")) {
        joins.push({topic, tag: body.params._gb_tab})
      }
    })
  })
  await page.goto(origin + "/robots.txt")
  await page.evaluate(value => sessionStorage.setItem("gb.runtime.tab", value), tag)
  await page.goto(origin + path)
  await page.locator("[data-phx-main].phx-connected").waitFor()
  const topic = "lv:" + await page.locator("[data-phx-main]").getAttribute("id")
  assert(joins.some(j => j.topic === topic && j.tag === tag))
  assert.equal(joins.filter(j => j.tag).length, 1)
  assert.equal(await page.evaluate(() => sessionStorage.getItem("gb.runtime.tab")), null)
  return {page, joins, topic}
}

async function stopAndWait(cli, id) {
  cli(["stop", id])
  let cut
  for (let i = 0; i < 100; i++) {
    cut = cli(["get", id])
    if (cut.state === "sealed") break
    await delay(20)
  }
  assert.equal(cut.state, "sealed")
  return cut
}

async function sealed(cli, {observation_id: id, epoch, selector}) {
  const cut = await stopAndWait(cli, id)
  assert(cut.coverage.enabled.includes("equality"))
  assert.deepEqual(cut.coverage.gaps, [])
  assert.equal(cut.missing, null)
  assert.deepEqual(cut.selector, selector)
  assert(cut.revision)
  const events = []
  let cursor
  do {
    const page = cli(["events", id, "--limit", "20", ...(cursor ? ["--cursor", cursor] : [])])
    assert.equal(page.observation_id, id)
    assert.equal(page.epoch, epoch)
    assert.equal(page.revision, cut.revision)
    events.push(...page.events)
    cursor = page.next_cursor
  } while (cursor)
  return {...cut, events}
}

function checkSave(cut, window, slow) {
  assert.equal(cut.match, "claimed")
  const {events, selector} = cut
  const callbacks = events.filter(e => e.kind === "lv.event")
  assert.deepEqual(callbacks.map(e => e.phase), ["start", "stop"])
  const [start, stop] = callbacks
  assert.equal(start.event_id, cut.root_event_id)
  assert.equal(start.view_id, selector.view_id)
  assert.equal(start.attrs.event, "save")
  assert.equal(start.attrs.view, view)
  assert.equal(start.attrs.connected, true)
  assert.equal(stop.span_id, start.span_id)
  assert(Number.isInteger(stop.duration_us) && stop.duration_us > 0)
  assert(events.every(e => e.root_id === cut.root_id))
  const audit = events.filter(e => e.kind === "domain.event" && e.attrs.action === "account.settings_updated")
  assert.equal(audit.length, 1)
  assert.equal(audit[0].parent_span_id, start.span_id)
  assert(window.events.some(e => e.view_id === start.view_id && e.attrs.event === "validate"))
  const queries = events.filter(e => e.kind === "db.query")
  assert(queries.length > 0)
  for (const query of queries) {
    assert.equal(query.parent_span_id, start.span_id)
    assert.equal(query.attrs.result, "ok")
    assert(Number.isInteger(query.duration_us))
  }
  if (slow) {
    assert(stop.duration_us >= 150000)
    assert(queries.some(e => e.attrs.query_us >= 150000))
  }
  const shared = window.events.filter(e => e.root_id === cut.root_id)
  assert.deepEqual(shared.map(e => e.event_id), events.map(e => e.event_id))
  console.error(`${cut.observation_id} ${cut.root_id}: ${stop.duration_us} µs, ${queries.length} queries`)
}

function diagnoseSave(diagnose, cut, other) {
  const pinned = ["--observation", cut.observation_id, "--snapshot", cut.revision]
  const index = diagnose(pinned)
  assert.equal(index.revision, cut.revision)
  assert.deepEqual(index.invocations.map(i => i.event_id), [cut.root_event_id])
  const [save] = index.invocations
  assert.equal(save.event, "save")
  assert.equal(save.root_id, cut.root_id)
  diagnose([...pinned, "--focus", other.root_event_id], "unknown_focus")

  const report = diagnose([...pinned, "--focus", save.event_id])
  assert.equal(report.revision, cut.revision)
  assert.equal(report.root_id, save.root_id)
  assert.equal(report.focus.source?.kind, "definition")
  assert.equal(report.focus.source.path, "app/apps/goodbase_web/lib/goodbase_web/live/account_settings_live.ex")
  assert(report.focus.source.line > 0)
  assert.equal(report.metrics["live_view.handler"].value, save.duration_us)
  assert(Number.isInteger(report.metrics["db.repeat"].value))
  const queries = cut.events.filter(e => e.kind === "db.query")
  assert.equal(report.focus.db.completions, queries.length)
  for (const field of ["queue_us", "query_us"]) {
    const samples = queries.map(q => q.attrs[field]).filter(Number.isInteger)
    const timing = report.focus.db[field]
    assert.equal(timing.population, queries.length)
    assert.equal(timing.samples, samples.length)
    assert.equal(timing.missing, queries.length - samples.length)
    assert.equal(timing.sum, samples.length ? samples.reduce((a, b) => a + b) : null)
  }
}

async function trial(context, fixture) {
  const {root, action} = fixture.workload
  const driver = actions.get(action)
  assert(driver, "missing browser action")
  const cli = client(fixture)
  const {page} = await tab(context, fixture, tags[0])
  await driver.prepare(page, fixture)
  const armed = cli(["start", "--tab", tags[0], "--view", root.view, "--event", root.event,
    "--grace-ms", "50", "--key", randomBytes(16).toString("hex")])
  assert.equal(armed.match, "armed")
  const tracer = client(fixture, "trace")
  const session = fixture.trace && tracer(["start", "--observation", armed.observation_id,
    "--view", armed.selector.view_id, "--mfa", driver.mfa, "--duration-ms", "15000"])
  let confirmation = "ok"
  try {
    await driver.execute(page, fixture)
  } catch (error) {
    if (error instanceof errors.TimeoutError) confirmation = "unknown"
    else if (error instanceof assert.AssertionError) confirmation = "failed"
    else throw error
  }
  let pending
  if (session) {
    tracer(["stop", session.trace_id])
    pending = tracer(["read", session.trace_id])
    assert(pending.events.length > 0)
    assert(pending.gaps.some(g => g.reason === "correlation_unavailable"))
    assert(pending.events.every(e => e.overlap_span_id === null))
  }
  const cut = await stopAndWait(cli, armed.observation_id)
  const trace = session && tracer(["read", session.trace_id])
  if (session) {
    assert.deepEqual(trace.events.map(e => e.event_id), pending.events.map(e => e.event_id))
    assert(trace.events.every(e => e.evidence === "unlinked"))
    assert(!trace.gaps.some(g => g.dimension === "correlation"))
  }
  const report = cut.match === "claimed" && cut.root_event_id ? client(fixture, "diagnose")([
    "--observation", cut.observation_id, "--snapshot", cut.revision, "--focus", cut.root_event_id,
    "--limit", "50",
  ]) : null
  if (report) {
    assert.equal(report.revision, cut.revision)
    assert.equal(report.root_id, cut.root_id)
    assert.equal(report.focus.module, root.view)
    assert.equal(report.focus.event, root.event)
  }
  require("node:fs").writeFileSync(fixture.output, JSON.stringify({
    observation_id: cut.observation_id, confirmation, report, trace,
  }), {flag: "wx"})
}

async function scenario(context, fixture) {
  const cli = client(fixture)
  const [a, b] = await Promise.all(tags.map(tag => tab(context, fixture, tag)))
  const arm = (tag, key) => [
    "start", "--tab", tag, "--view", view, "--event", "save", "--grace-ms", "50", "--key", key,
  ]
  const window = cli(["start", "--window", "--grace-ms", "50"])
  const first = arm(tags[0], "agent-a")
  cli(first, "lost")
  cli(arm(tags[0], "contender"), "target_busy")
  const left = cli(first)
  const right = cli(arm(tags[1], "agent-b"))
  assert.notEqual(left.observation_id, right.observation_id)
  assert.notEqual(left.selector.view_id, right.selector.view_id)
  const status = cli(["status"])
  assert.equal(status.occupancy.sessions, 3)
  assert.equal(status.occupancy.active, 3)
  assert.equal(left.epoch, status.epoch)
  assert.equal(right.epoch, status.epoch)

  await Promise.all([select(a.page, zones[0]), select(b.page, zones[1])])
  for (const selection of [left, right]) {
    assert.equal(cli(["get", selection.observation_id]).match, "armed")
  }
  const [, , poll] = await Promise.all([
    save(a.page, zones[0]),
    save(b.page, zones[1]),
    context.request.get(fixture.origin + fixture.path),
  ])
  assert(poll.ok())
  const one = await sealed(cli, left)
  const two = await sealed(cli, right)
  const both = await sealed(cli, window)
  assert(both.events.some(e => e.kind === "http.request" && e.phase === "stop"))
  assert.notEqual(one.root_id, two.root_id)
  checkSave(one, both, true)
  checkSave(two, both, false)
  const diagnose = client(fixture, "diagnose")
  diagnoseSave(diagnose, one, two)
  diagnoseSave(diagnose, two, one)
  const overview = client(fixture, "overview")([])
  assert.match(overview.build_id, /^build_[0-9a-f]{32}$/)
  const args = ["--observation", one.observation_id, "--snapshot", one.revision, "--focus", one.root_event_id]
  const initial = diagnose(args)
  assert.equal(initial.build_id, overview.build_id)
  const fs = require("node:fs")
  const path = "apps/goodbase_web/lib/goodbase_web/live/account_settings_live.ex"
  assert.match(fs.realpathSync(path), /^\/tmp\/gb-browser\.[^/]+\/app\/apps\//)
  fs.writeFileSync("original.json", JSON.stringify({id: initial.build_id, line: initial.focus.source.line}), {flag: "wx"})
  fs.writeFileSync(path, "\n" + fs.readFileSync(path, "utf8"))
  const stale = diagnose(args)
  assert.equal(stale.build_id, initial.build_id)
  assert.equal(stale.focus.source_gap, "source_stale")
  assert.equal(stale.focus.source, undefined)
  assert.deepEqual(stale.metrics, initial.metrics)
  assert.equal(cli(first).observation_id, one.observation_id)

  const rejoined = a.page.waitForEvent("websocket").then(socket =>
    socket.waitForEvent("framereceived", ({payload}) => {
      const [, , topic, event, body] = JSON.parse(payload)
      return topic === a.topic && event === "phx_reply" && body.status === "ok"
    })
  )
  await a.page.evaluate(() => {
    const socket = window.liveSocket.getSocket()
    socket.disconnect(() => socket.connect())
  })
  await rejoined
  assert.deepEqual(a.joins.filter(j => j.topic === a.topic).map(j => j.tag), [tags[0], undefined])
  assert.equal(a.joins.filter(j => j.tag).length, 1)
  cli(arm(tags[0], "replay"), "target_lost")
}

async function main() {
  const input = createInterface({input: process.stdin})
  const [line] = await once(input, "line")
  input.close()
  process.stdin.pause()
  const fixture = JSON.parse(line)
  const browser = await chromium.launch({executablePath: "/usr/bin/chromium", chromiumSandbox: true})
  try {
    const context = await browser.newContext({serviceWorkers: "block"})
    context.setDefaultTimeout(7000)
    await context.route("**/*", route => new URL(route.request().url()).origin === fixture.origin
      ? route.continue() : route.abort())
    await context.addCookies([{...fixture.cookie, url: fixture.origin, httpOnly: true, sameSite: "Lax"}])
    assert((await context.request.get(fixture.origin + fixture.path)).ok())
    if (fixture.output) await trial(context, fixture)
    else await scenario(context, fixture)
  } finally {
    await browser.close()
  }
}

main().catch(error => {
  console.error(error)
  process.exitCode = 1
})
