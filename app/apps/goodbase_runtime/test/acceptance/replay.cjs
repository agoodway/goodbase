// The verifier owns timing and workload verdicts. Require source evidence as well.
const {readFileSync} = require("node:fs")
const {join} = require("node:path")
const [, , dir, workload, exitCode, repeated, batched] = process.argv
const path = "app/apps/goodbase/lib/goodbase/notifications.ex"
const gaps = []
const sourceGaps = []
const {rank} = require("./ranking.cjs")
const capture = exitCode === "capture"
const diagnosis = {}
const outcomes = {}
let failed = false
const comparison = capture ? {} : read("compare.json")
const policy = capture ? {} : read("policy.json")
const {status, checks} = comparison.data ?? {}

function read(file) {
  try {
    return JSON.parse(readFileSync(join(dir, file), "utf8"))
  } catch (error) {
    if (error.code !== "ENOENT") throw error
    gaps.push(file)
    return {}
  }
}

function site(source, line) {
  return source?.kind === "callsite" && source.path === path && source.line === Number(line)
}

function attributed(report, trial, side) {
  const focus = report.focus
  const queries = focus.queries
  if (focus.omitted_queries !== 0 || !Array.isArray(queries)) return false
  if (!repeated) {
    return queries.length === trial.metrics?.["db.queries"]?.value &&
      queries.every(q => q.source?.kind === "callsite" && q.source.line > 0 && q.source.path)
  }
  // Permission checks also read, equally on both sides, so count only the writes and repeated reads.
  const updates = queries.filter(q => q.operation === "UPDATE")
  const groups = report.findings?.filter(f => f.code === "db.repeat")
  if (side === "after") {
    return groups?.length === 0 && updates.length === 1 && site(updates[0].source, batched)
  }
  const group = groups?.[0]
  return groups?.length === 1 && group.owner === focus.span_id &&
    group.hypothesis === "possible_loop" && group.count === 12 &&
    group.missing_sites === 0 && group.omitted_sites === 0 &&
    group.sites?.length === 1 && group.sites[0].count === 12 && site(group.sites[0], repeated) &&
    trial.metrics?.["db.repeat"]?.refs?.some(r => r.kind === "finding" && r.id === group.id) &&
    updates.length === 12 &&
    queries.filter(q => q.operation === "SELECT" && site(q.source, repeated)).length === 12
}

function inspect(side) {
  const prefix = capture ? "" : side
  const documents = []
  const fixture = read(join(prefix, "fixture.json"))
  const run = read(join(prefix, "run.json"))
  const plan = run.workload
  const ids = new Set()
  if (fixture.delay_ms !== 0 || plan?.id !== workload ||
      run.environment?.capture?.trace !== "off" || !run.build_id || !run.run_id ||
      !Array.isArray(run.samples) || !run.samples.length || run.samples.length !== plan.trials) {
    gaps.push(side + "/capture")
    return
  }
  const ref = comparison.data?.[side === "before" ? "baseline" : "candidate"]
  if (!capture && (!ref || ref.run_id !== run.run_id || ref.build_id !== run.build_id)) gaps.push(side + "/identity")
  outcomes[side] = []
  if (fixture.outcomes?.length !== plan.trials) gaps.push(side + "/outcomes")
  for (const [index, trial] of run.samples.entries()) {
    const file = join(prefix, "diagnosis-" + (index + plan.warmups) + ".json")
    const document = read(file)
    documents.push(document)
    const {report, confirmation, observation_id} = document
    const exceptions = trial.metrics?.["observation.exceptions"]?.value
    if (exceptions > 0) failed = true
    if (trial.gaps?.length !== 0 || report?.coverage?.status !== "complete" ||
        trial.metrics?.["observation.roots"]?.value !== 1 || exceptions !== 0) gaps.push(file)
    const outcome = fixture.outcomes?.[index]
    if (!outcome || outcome.observation_id !== trial.observation_id) {
      gaps.push(side + "/outcomes")
    } else {
      const {browser, database} = outcome
      outcomes[side].push({observation_id: trial.observation_id, browser, database})
      if (browser === false || database === false) failed = true
      if (browser !== true || database !== true) gaps.push(side + "/outcomes")
    }
    if (trial.outcome === "failed") failed = true
    const focus = report?.focus
    for (const event of [focus, ...(focus?.queries ?? [])]) {
      if (event?.source_gap) sourceGaps.push({file, event_id: event.event_id, code: event.source_gap})
    }
    if (!focus || !observation_id || ids.has(observation_id) || observation_id !== trial.observation_id ||
        trial.outcome !== "ok" || confirmation !== "ok" || report.build_id !== run.build_id ||
        report.revision !== trial.revision || focus.event_id !== trial.root_event_id ||
        focus.module !== plan.root.view || focus.event !== plan.root.event ||
        focus.source?.kind !== "definition" || !focus.source.path || !focus.source.line || !attributed(report, trial, side)) gaps.push(file)
    ids.add(observation_id)
  }
  diagnosis[side] = rank(run, documents)
  for (const gap of diagnosis[side].gaps) gaps.push(side + "/" + gap)
  return {run_id: run.run_id, build_id: run.build_id}
}

const before = inspect("before")
const after = capture ? undefined : inspect("after")
if (!capture && before?.build_id === after?.build_id) gaps.push("distinct_builds")
const missing = repeated ? read("missing.json") : undefined
if (missing && (!missing.ok || missing.data.status !== "inconclusive" ||
    !missing.data.gaps.some(g => g.code === "missing_trial" && g.side === "candidate" && g.trial === 2))) {
  gaps.push("missing_trial_control")
}
if (!capture && (!comparison.ok || comparison.data.workload !== workload || comparison.data.exit_code !== Number(exitCode) ||
    !checks?.length || checks.length !== policy.checks?.length ||
    !policy.checks.every(c => checks.some(r => r.id === c.id && r.metric === c.metric &&
      r.test === c.test && r.reduce === c.reduce && r.limit === c.limit)))) gaps.push("comparison")
const verdict = failed || status === "fail" ? "fail" : (capture || status === "pass") && !gaps.length ? "pass" : "inconclusive"
console.log(JSON.stringify({
  schema: "gb.runtime.investigation.v1", diagnosis, outcomes, comparison_gaps: comparison.data?.gaps ?? [],
  status: verdict, workload, before, after, gaps: [...new Set(gaps)], source_gaps: sourceGaps,
  missing_trial: missing?.data?.status,
  expected_source: repeated && {path, repeated: Number(repeated), batched: Number(batched)},
  checks: checks ?? [],
}, null, 2))
process.exitCode = {pass: 0, fail: 1, inconclusive: 3}[verdict]
