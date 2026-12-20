// Exercise the extra evidence gate independently of the CLI's policy evaluator.
const test = require("node:test")
const assert = require("node:assert/strict")
const {spawnSync} = require("node:child_process")
const {mkdtempSync, mkdirSync, writeFileSync, rmSync} = require("node:fs")
const {tmpdir} = require("node:os")
const {join} = require("node:path")

test("replay ties custom checks to the measured actions and distinct builds", t => {
  const dir = mkdtempSync(join(tmpdir(), "gb-replay-"))
  t.after(() => rmSync(dir, {recursive: true}))
  const write = (file, value) => writeFileSync(join(dir, file), JSON.stringify(value))
  const workload = {id: "demo", warmups: 2, trials: 1, root: {view: "Live", event: "save"}}
  const check = {id: "one", metric: "db.queries", test: "eq", limit: 1, reduce: "max"}
  const data = {workload: workload.id, exit_code: 0, status: "pass", checks: [check]}
  write("policy.json", {checks: [check]})
  for (const side of ["before", "after"]) {
    mkdirSync(join(dir, side))
    const identity = {run_id: "run_" + side, build_id: "build_" + side}
    data[side === "before" ? "baseline" : "candidate"] = identity
    const sample = {observation_id: side, revision: "rev", root_event_id: "event", outcome: "ok",
      gaps: [], metrics: {"observation.exceptions": {value: 0}, "observation.roots": {value: 1},
        "db.repeat": {value: 0}, "db.queries": {value: 1}}}
    write(side + "/run.json", {...identity, workload, samples: [sample], environment: {capture: {trace: "off"}}})
    write(side + "/fixture.json", {delay_ms: 0, outcomes: [{observation_id: side, browser: true, database: true}]})
    const source = {kind: "definition", path: "app/apps/goodbase_web/lib/live.ex", line: 10}
    const focus = {duration_us: 15, event_id: "event", module: "Live", event: "save", source, omitted_queries: 0,
      queries: [{event_id: "q", query_us: 10, operation: "SELECT", source: {...source, kind: "callsite"}}]}
    write(side + "/diagnosis-2.json", {confirmation: "ok", observation_id: side,
      report: {coverage: {status: "complete"}, observation_id: side, root_event_id: "event", findings: [], build_id: identity.build_id, revision: "rev", focus}})
  }
  function evaluate(expected) {
    write("compare.json", {ok: true, data})
    const result = spawnSync(process.execPath, [join(__dirname, "replay.cjs"), dir, workload.id,
      String(data.exit_code)], {encoding: "utf8"})
    assert.equal(result.status, expected, result.stderr || result.stdout)
    return JSON.parse(result.stdout)
  }
  assert.equal(evaluate(0).status, "pass")
  const fixture = require(join(dir, "after/fixture.json"))
  for (const [value, exit] of [[false, 1], [null, 3], [true, 0]]) {
    fixture.outcomes[0].database = value
    write("after/fixture.json", fixture)
    assert.equal(evaluate(exit).outcomes.after[0].database, value)
  }
  data.candidate.run_id = "wrong"
  assert.deepEqual(evaluate(3).gaps, ["after/identity"])
  data.candidate.run_id = "run_after"
  const file = "after/diagnosis-2.json"
  const action = require(join(dir, file))
  action.report.focus.queries = [{event_id: "q", source_gap: "source_limit"}]
  write(file, action)
  assert.deepEqual(evaluate(3).source_gaps, [{file, event_id: "q", code: "source_limit"}])
  rmSync(join(dir, file))
  assert.equal(evaluate(3).status, "inconclusive")
  data.status = "fail"
  data.exit_code = 1
  assert.equal(evaluate(1).status, "fail")
})
