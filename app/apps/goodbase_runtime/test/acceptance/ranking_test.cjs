const test = require("node:test")
const assert = require("node:assert/strict")
const {rank} = require("./ranking.cjs")

function fixture() {
  const site = {kind: "callsite", path: "app/apps/goodbase/lib/accounts.ex", line: 12}
  const root = {view: "Live", event: "save"}
  const samples = ["one", "two"].map(observation_id => ({
    observation_id, revision: "rev", root_event_id: "root",
    metrics: {"db.queries": {value: 3}, "db.repeat": {value: 1}},
  }))
  const run = {build_id: "build", workload: {root}, samples, environment: {capture: {trace: "off"}}}
  const docs = samples.map(({observation_id}, i) => {
    const times = i ? [4, 5, 6] : [1, 8, 3]
    const focus = {
      module: root.view, event: root.event, event_id: "root", span_id: "span", duration_us: 20 + i,
      source: {...site, kind: "definition"}, omitted_queries: 0,
      queries: times.map((query_us, j) => ({
        event_id: "query" + j, operation: "SELECT", source: site, query_us, queue_us: 10 - query_us,
      })),
    }
    const findings = [{code: "db.repeat", id: "group" + i, owner: "span", count: 3,
      samples: 3, query_us_sum: i ? 15 : 12, sites: [{...site, count: 3}]}]
    return {observation_id, report: {observation_id, build_id: "build", revision: "rev",
      root_event_id: "root", focus, findings}}
  })
  return {run, docs}
}

test("rankings link each cost to its own observation and truncate only after sorting", () => {
  const {run, docs} = fixture()
  const result = rank(run, docs)
  assert.deepEqual(result.gaps, [])
  assert.deepEqual(result.callbacks.map(row => row.duration_us), [21, 20])
  assert.deepEqual(result.queries.map(row => row.query_us), [8, 6, 5, 4, 3])
  assert.equal(result.omitted.queries, 1)
  assert.equal(result.queries[0].event_id, "query1")
  assert.equal(result.queries[0].observation_id, "one")
  assert.deepEqual(result.repeated_reads.map(row => row.finding_id), ["group1", "group0"])
  assert.equal(result.repeated_reads[0].sites[0].count, 3)
  assert.equal(result.repeated_reads[0].trial, 2)
})

test("unverified source gaps retain cost but never supply navigation or inferred sites", () => {
  const {run, docs} = fixture()
  const focus = docs[0].report.focus
  focus.queries[1].source_gap = "source_stale"
  focus.source.path = "app/apps/goodbase/lib/../secret.ex"
  const result = rank(run, docs)
  assert.equal(result.queries[0].query_us, 8)
  assert.equal(result.queries[0].source, null)
  assert.equal(result.callbacks[1].source, null)
  assert.deepEqual(result.repeated_reads[1].sites, [])
  assert.deepEqual(result.gaps, ["trial_1/definition", "trial_1/callsite", "trial_1/sites"])
})

test("partial timing is unknown, never zero", () => {
  const {run, docs} = fixture()
  docs[1].report.focus.duration_us = null
  docs[1].report.findings[0].samples = 2
  const result = rank(run, docs)
  assert.deepEqual(result.gaps, ["trial_2/timing"])
  assert.equal(result.callbacks[1].duration_us, null)
  assert.equal(result.repeated_reads[1].query_us_sum, null)
})

test("exclude traced, absent or mismatched evidence", () => {
  const {run, docs} = fixture()
  docs[0].report.revision = "other"
  docs[1].trace = {}
  assert.deepEqual(rank(run, docs).gaps, ["trial_1/identity", "trial_2/trace"])
  assert.deepEqual(rank(run, docs).queries, [])
  assert.deepEqual(rank(run, []).callbacks, [])
})
