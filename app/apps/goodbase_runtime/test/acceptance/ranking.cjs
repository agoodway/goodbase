// Rank measured events within one build. Query fingerprints never cross observations.
const limit = 5

function location(source, kind) {
  if (source?.kind !== kind || !Number.isSafeInteger(source.line) || source.line < 1) return null
  const {path, line} = source
  if (typeof path !== "string" || path.length > 512 ||
      !/^app\/apps\/goodbase(?:_web)?\/lib\/[\w./-]+\.ex$/.test(path) ||
      path.split("/").some(part => ["", ".", "..", ".ex"].includes(part))) return null
  return {kind, path, line}
}

function rank(run, documents) {
  const callbacks = [], queries = [], repeated_reads = []
  const gaps = new Set()
  const seen = new Set()

  for (const [index, sample] of run.samples.entries()) {
    const document = documents[index]
    const report = document?.report
    const focus = report?.focus
    const trial = index + 1
    const gap = code => gaps.add(`trial_${trial}/${code}`)
    const ref = {trial, observation_id: sample.observation_id}
    if (!focus || !ref.observation_id || seen.has(ref.observation_id) ||
        document.observation_id !== ref.observation_id || report.observation_id !== ref.observation_id ||
        report.build_id !== run.build_id || report.revision !== sample.revision ||
        report.root_event_id !== sample.root_event_id || focus.event_id !== sample.root_event_id ||
        focus.module !== run.workload.root.view || focus.event !== run.workload.root.event) {
      gap("identity")
      continue
    }
    seen.add(ref.observation_id)
    if (document.trace || run.environment?.capture?.trace !== "off") {
      gap("trace")
      continue
    }

    const source = (event, kind) => {
      const site = event.source_gap ? null : location(event.source, kind)
      if (!site) gap(kind)
      return site
    }
    const cost = value => {
      if (Number.isSafeInteger(value) && value >= 0) return value
      gap("timing")
      return null
    }
    callbacks.push({...ref, event_id: focus.event_id, module: focus.module, event: focus.event,
      duration_us: cost(focus.duration_us), source: source(focus, "definition")})

    const rows = Array.isArray(focus.queries) ? focus.queries : []
    if (focus.omitted_queries !== 0 || rows.length !== sample.metrics?.["db.queries"]?.value) gap("queries")
    const events = new Set()
    const reads = new Map()
    for (const query of rows) {
      if (!query?.event_id || events.has(query.event_id)) {
        gap("query_identity")
        continue
      }
      events.add(query.event_id)
      const site = source(query, "callsite")
      if (site && query.operation === "SELECT") {
        const key = site.path + ":" + site.line
        reads.set(key, (reads.get(key) ?? 0) + 1)
      }
      queries.push({...ref, event_id: query.event_id, operation: query.operation,
        query_us: cost(query.query_us), queue_us: query.queue_us, source: site})
    }

    const groups = Array.isArray(report.findings) ?
      report.findings.filter(f => f?.code === "db.repeat" && f.owner === focus.span_id) : []
    if (groups.length !== sample.metrics?.["db.repeat"]?.value) gap("repeated_reads")
    for (const group of groups) {
      if (!group.id || !group.owner) {
        gap("finding_identity")
        continue
      }
      const sites = []
      for (const site of Array.isArray(group.sites) ? group.sites : []) {
        const verified = location(site, "callsite")
        if (!verified || !Number.isSafeInteger(site.count) || site.count < 1) continue
        const key = site.path + ":" + site.line
        const available = reads.get(key) ?? 0
        if (site.count > available) continue
        reads.set(key, available - site.count)
        sites.push({...verified, count: site.count})
      }
      if (group.missing_sites || group.omitted_sites ||
          sites.reduce((n, site) => n + site.count, 0) !== group.count) gap("sites")
      repeated_reads.push({...ref, finding_id: group.id, event_id: focus.event_id,
        count: group.count, sites, query_us_sum: cost(group.samples === group.count ? group.query_us_sum : null)})
    }
  }

  function top(rows, metric) {
    return rows.sort((a, b) => (b[metric] ?? -1) - (a[metric] ?? -1)).slice(0, limit)
  }
  const omitted = rows => Math.max(0, rows.length - limit)
  return {
    callbacks: top(callbacks, "duration_us"),
    queries: top(queries, "query_us"),
    repeated_reads: top(repeated_reads, "query_us_sum"),
    omitted: {callbacks: omitted(callbacks), queries: omitted(queries), repeated_reads: omitted(repeated_reads)},
    gaps: [...gaps],
  }
}

module.exports = {rank}
