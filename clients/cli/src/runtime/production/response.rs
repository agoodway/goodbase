use super::{
    MAX_BYTES, Reply, contract,
    request::{Read, build, handle, label, observation, outcome, token, uuid},
    scope,
};
use chrono::{DateTime, Utc};
use serde::{Deserialize, Serialize, de::DeserializeOwned};
use serde_json::Value;
use std::fmt::Write;

fn utc(s: &str) -> bool {
    s.len() <= 27 && s.ends_with('Z') && DateTime::parse_from_rfc3339(s).is_ok()
}

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct Envelope<T> {
    version: u8,
    operation: String,
    profile: String,
    schema: String,
    redaction: String,
    ok: bool,
    error: (),
    worktree_id: (),
    runtime_id: Option<String>,
    deployment: String,
    request_id: String,
    captured_at: String,
    as_of: String,
    duration_ms: u16,
    status: String,
    coverage: Coverage,
    omitted: Vec<String>,
    next_cursor: Option<String>,
    data: T,
}

type Interval = [Option<String>; 2];

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct Coverage {
    scope: String,
    complete: bool,
    truncated: bool,
    gaps: Vec<Gap>,
    requested: Option<Interval>,
    observed: Option<Interval>,
    intervals: Option<Vec<Interval>>,
    sources: Option<Sources>,
}

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct Sources {
    liveview: Option<String>,
    db: Option<String>,
    trace: Option<String>,
}

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct Gap {
    code: String,
    source: Option<String>,
    omitted: Option<u64>,
}

impl Coverage {
    fn valid(&self, read: &Read, status: &str) -> bool {
        self.scope == scope(read.operation)
            && if self.complete {
                status == "complete" && !self.truncated && self.gaps.is_empty()
            } else {
                status == "partial"
            }
            && self
                .gaps
                .iter()
                .all(|g| label(&g.code) && g.source.as_deref().is_none_or(label))
            && self
                .requested
                .iter()
                .chain(&self.observed)
                .chain(self.intervals.iter().flatten())
                .all(|pair| pair.iter().flatten().all(|s| utc(s)))
            && self.sources.as_ref().is_none_or(|s| {
                s.trace.as_deref().is_none_or(|v| v == "disabled")
                    && [s.liveview.as_deref(), s.db.as_deref()]
                        .into_iter()
                        .flatten()
                        .all(|v| {
                            matches!(
                                v,
                                "complete"
                                    | "partial"
                                    | "disabled"
                                    | "unavailable"
                                    | "unverified"
                                    | "absent"
                            )
                        })
            })
    }
}

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct Directory {
    nodes: Vec<Node>,
    partial: Option<bool>,
    truncated: Option<bool>,
    capabilities: Option<Vec<String>>,
    limits: Option<Limits>,
    rules: Option<Vec<Rule>>,
    sink: Option<String>,
}
#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct Node {
    runtime_id: String,
    release_id: String,
    last_seen: String,
}

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct Limits {
    history_seconds: Option<u32>,
    history_events: Option<u32>,
    read_ms: Option<u32>,
    response_bytes: Option<u32>,
    incident_events: Option<u32>,
    retention_seconds: Option<u32>,
}

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct Rule {
    id: String,
    action: String,
    kind: String,
    enabled: bool,
    reason: Option<String>,
    threshold_us: Option<u64>,
}

fn directory(data: &Directory, read: &Read, human: &mut String) -> Option<()> {
    if data.nodes.len() > read.limit
        || !data.capabilities.iter().flatten().all(|s| label(s))
        || !data
            .sink
            .as_deref()
            .is_none_or(|s| matches!(s, "off" | "available" | "unavailable"))
    {
        return None;
    }
    writeln!(human, "nodes returned {}", data.nodes.len()).ok()?;
    if let Some(caps) = &data.capabilities {
        writeln!(human, "capabilities {}", caps.join(", ")).ok()?;
    }
    if let Some(limits) = &data.limits {
        for (key, value) in serde_json::to_value(limits).ok()?.as_object()? {
            if !value.is_null() {
                writeln!(human, "limit {key} {value}").ok()?;
            }
        }
    }
    for node in &data.nodes {
        if !handle(&node.runtime_id, "ri_") || !label(&node.release_id) || !utc(&node.last_seen) {
            return None;
        }
        writeln!(
            human,
            "{}  release {}  seen {}",
            node.runtime_id, node.release_id, node.last_seen
        )
        .ok()?;
    }
    for rule in data.rules.iter().flatten() {
        if !label(&rule.id)
            || !label(&rule.action)
            || !matches!(rule.kind.as_str(), "slow_liveview" | "liveview_exception")
            || !rule.reason.as_deref().is_none_or(label)
        {
            return None;
        }
        writeln!(
            human,
            "rule {}  {}  {}  enabled {}  {}",
            rule.id,
            rule.kind,
            rule.action,
            rule.enabled,
            rule.reason.as_deref().unwrap_or("")
        )
        .ok()?;
    }
    if let Some(sink) = &data.sink {
        writeln!(human, "sink {sink}").ok()?;
    }
    Some(())
}

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct Page {
    runtime_id: Option<String>,
    observations: Option<Vec<Evidence>>,
    incidents: Option<Vec<Evidence>>,
    suppression: Option<Suppression>,
}
#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct Suppression {
    count: Option<u64>,
    last_reason: Option<String>,
    window: Option<Interval>,
}

fn page(data: &Page, read: &Read, human: &mut String) -> Option<()> {
    let rows = match (read.operation, &data.observations, &data.incidents) {
        ("observations", Some(rows), None)
            if data
                .runtime_id
                .as_deref()
                .is_none_or(|n| Some(n) == read.node) =>
        {
            rows
        }
        ("incidents", None, Some(rows)) if data.runtime_id.is_none() => rows,
        _ => return None,
    };
    if rows.len() > read.limit {
        return None;
    }
    writeln!(human, "{} returned {}", read.operation, rows.len()).ok()?;
    if let Some(s) = &data.suppression {
        if !s.last_reason.as_deref().is_none_or(label)
            || !s.window.iter().flatten().flatten().all(|t| utc(t))
        {
            return None;
        }
        writeln!(
            human,
            "suppressed {}  last {}",
            number(s.count),
            s.last_reason.as_deref().unwrap_or("unknown")
        )
        .ok()?;
    }
    for row in rows {
        evidence(row, read, human)?;
    }
    Some(())
}

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct Evidence {
    observation_id: String,
    runtime_id: Option<String>,
    release_id: String,
    action: String,
    epoch: Option<String>,
    revision: Option<String>,
    started_at: Option<String>,
    ended_at: Option<String>,
    incident_id: Option<String>,
    rule_id: Option<String>,
    policy_version: Option<u64>,
    trigger_event_id: Option<String>,
    triggered_at: Option<String>,
    sealed_at: Option<String>,
    expires_at: Option<String>,
    threshold_us: Option<u64>,
    duration_us: Option<u64>,
    db: Option<Db>,
    events: Option<Vec<Event>>,
    attachment: Option<Attachment>,
}

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct Db {
    observed_queries: Option<u64>,
    query_samples: Option<u64>,
    total_samples: Option<u64>,
    queue_samples: Option<u64>,
    decode_samples: Option<u64>,
    query_time_us: Option<u64>,
    total_time_us: Option<u64>,
    queue_time_us: Option<u64>,
    decode_time_us: Option<u64>,
    top_shape: Option<String>,
    top_count: Option<u64>,
}

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct Event {
    event_id: String,
    seq: String,
    phase: String,
    at: String,
    kind: String,
    shape: Option<String>,
    duration_us: Option<u64>,
}

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct Attachment {
    state: String,
    occurrence_id: Option<String>,
}

fn shape(s: &str) -> bool {
    s.strip_prefix("q_")
        .is_some_and(|n| n.parse::<u32>().is_ok_and(|v| v > 0 && n == v.to_string()))
}

fn number(n: Option<u64>) -> String {
    n.map_or_else(|| "unknown".into(), |n| n.to_string())
}

fn evidence(row: &Evidence, read: &Read, human: &mut String) -> Option<()> {
    let boot = row.runtime_id.as_deref().or(read.node)?;
    if !handle(boot, "ri_")
        || read.node.is_some_and(|n| n != boot)
        || !observation(&row.observation_id)
        || !label(&row.release_id)
        || !label(&row.action)
        || read.action.is_some_and(|a| a != row.action)
        || row
            .epoch
            .as_ref()
            .is_some_and(|e| !handle(e, "ep_") || e[3..] != row.observation_id[4..36])
        || row.revision.as_deref().is_some_and(|r| !handle(r, "rev_"))
        || ![
            &row.started_at,
            &row.ended_at,
            &row.triggered_at,
            &row.sealed_at,
            &row.expires_at,
        ]
        .into_iter()
        .flatten()
        .all(|t| utc(t))
    {
        return None;
    }
    let id = if read.node.is_some() {
        if row.incident_id.is_some()
            || row.attachment.is_some()
            || row.trigger_event_id.is_some()
            || row.rule_id.is_some()
            || row.triggered_at.is_some()
            || row.threshold_us.is_some()
            || row.policy_version.is_some()
            || row.expires_at.is_some()
        {
            return None;
        }
        &row.observation_id
    } else {
        let incident = row.incident_id.as_ref()?;
        if !handle(incident, "inc_")
            || !label(row.rule_id.as_ref()?)
            || row.triggered_at.is_none()
            || row
                .trigger_event_id
                .as_ref()
                .is_some_and(|s| !handle(s, "ev_"))
        {
            return None;
        }
        let attachment = row.attachment.as_ref()?;
        match (
            attachment.state.as_str(),
            attachment.occurrence_id.as_deref(),
        ) {
            ("linked", Some(id)) if uuid(id) => (),
            ("off" | "unavailable" | "pending" | "unmatched" | "failed" | "removed", None) => (),
            _ => return None,
        }
        if read.occurrence.is_some() && read.occurrence != attachment.occurrence_id.as_deref() {
            return None;
        }
        writeln!(
            human,
            "{incident}  rule {}  {}  link {} {}",
            row.rule_id.as_ref()?,
            row.triggered_at.as_ref()?,
            attachment.state,
            attachment.occurrence_id.as_deref().unwrap_or("")
        )
        .ok()?;
        incident
    };
    if read.id.is_some_and(|i| i != id) {
        return None;
    }
    writeln!(
        human,
        "{}  {boot}  release {}  {}  duration_us {}",
        row.observation_id,
        row.release_id,
        row.action,
        number(row.duration_us)
    )
    .ok()?;
    if let Some(db) = &row.db {
        writeln!(human, "queries {}", number(db.observed_queries)).ok()?;
        for (name, sum, samples) in [
            ("query", db.query_time_us, db.query_samples),
            ("queue", db.queue_time_us, db.queue_samples),
            ("decode", db.decode_time_us, db.decode_samples),
            ("total", db.total_time_us, db.total_samples),
        ] {
            if samples.is_some_and(|n| db.observed_queries.is_none_or(|total| n > total))
                || sum.is_some() && (samples.is_none() || samples != db.observed_queries)
            {
                return None;
            }
            writeln!(
                human,
                "{name}_time_us {}  samples {}/{}",
                number(sum),
                number(samples),
                number(db.observed_queries)
            )
            .ok()?;
        }
        match (&db.top_shape, db.top_count) {
            (Some(q), Some(count))
                if shape(q) && count > 0 && db.observed_queries.is_none_or(|n| count <= n) =>
            {
                writeln!(human, "shape {q}  count {count}").ok()?
            }
            (None, None) => (),
            _ => return None,
        }
    }
    if let Some(events) = &row.events {
        if read.id.is_none() || events.len() > if read.node.is_some() { 1000 } else { 100 } {
            return None;
        }
        let mut previous = 0;
        for event in events {
            let seq = event.seq.parse::<u64>().ok()?;
            let kind = match event.kind.as_str() {
                "db.query" => event.phase == "point" && event.shape.as_deref().is_none_or(shape),
                "lv.mount"
                | "lv.params"
                | "lv.event"
                | "lv.component_event"
                | "lv.render"
                | "lv.component_update" => {
                    matches!(event.phase.as_str(), "start" | "stop" | "exception")
                        && event.shape.is_none()
                }
                _ => false,
            };
            if !kind
                || seq <= previous
                || seq.to_string() != event.seq
                || !handle(&event.event_id, "ev_")
                || !utc(&event.at)
            {
                return None;
            }
            previous = seq;
            writeln!(
                human,
                "  {seq}  {}  {} {}  duration_us {}  {}",
                event.at,
                event.kind,
                event.phase,
                number(event.duration_us),
                event.shape.as_deref().unwrap_or("")
            )
            .ok()?;
        }
    }
    Some(())
}

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct Examples {
    requested: [String; 2],
    // Null is meaningful here, so an absent key is an error.
    #[serde(deserialize_with = "Option::deserialize")]
    searchable: Option<[String; 2]>,
    examples: Vec<Example>,
}

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct Example {
    incident_id: String,
    release_id: String,
    action: String,
    duration_us: u64,
    operation: Operation,
}

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct Operation {
    status: String,
    name: String,
    revision: u64,
    build_id: String,
    duration_us: u64,
    outcome: String,
    completed_at: String,
}

fn instant(s: &str) -> Option<DateTime<Utc>> {
    utc(s)
        .then(|| DateTime::parse_from_rfc3339(s).ok())?
        .map(|at| at.to_utc())
}

fn examples(data: &Examples, read: &Read, human: &mut String) -> Option<()> {
    let window = read.window.as_ref()?;
    if data.requested != [window.from, window.to] || data.examples.len() > read.limit {
        return None;
    }
    writeln!(
        human,
        "operation {} revision {}",
        window.operation, window.revision
    )
    .ok()?;
    if let Some(outcome) = window.outcome {
        writeln!(human, "outcome {outcome}").ok()?;
    }
    if let Some(build) = window.build {
        writeln!(human, "build {build}").ok()?;
    }
    writeln!(human, "requested {} to {}", window.from, window.to).ok()?;
    let searchable = if let Some([from, to]) = &data.searchable {
        let (start, end) = (instant(from)?, instant(to)?);
        if start >= end || start < instant(window.from)? || end > instant(window.to)? {
            return None;
        }
        writeln!(human, "searchable {from} to {to}").ok()?;
        Some(start..end)
    } else {
        writeln!(human, "searchable none").ok()?;
        None
    };
    if data.examples.is_empty() {
        writeln!(human, "No retained examples for this account and window.").ok()?;
    }
    for row in &data.examples {
        let found = &row.operation;
        if !handle(&row.incident_id, "inc_")
            || !label(&row.release_id)
            || !label(&row.action)
            || row.duration_us > 86_400_000_000
            || found.status != "complete"
            || found.name != window.operation
            || found.revision != u64::from(window.revision)
            || !build(&found.build_id)
            || window.build.is_some_and(|s| s != found.build_id)
            || !outcome(&found.outcome)
            || window.outcome.is_some_and(|s| s != found.outcome)
            || found.duration_us > row.duration_us + 1
            || found.completed_at.len() != 27
            || !searchable
                .as_ref()?
                .contains(&instant(&found.completed_at)?)
        {
            return None;
        }
        writeln!(
            human,
            "{}  release {}  build {}  {}  handler_us {}  operation_us {}  {}  completed {}",
            row.incident_id,
            row.release_id,
            found.build_id,
            row.action,
            row.duration_us,
            found.duration_us,
            found.outcome,
            found.completed_at
        )
        .ok()?;
    }
    writeln!(
        human,
        "Examples expire with their incidents, within 24 hours."
    )
    .ok()?;
    if !data.examples.is_empty() {
        writeln!(
            human,
            "Incident detail: {} runtime incident ID --production --env {}{} --deployment {} --reason {}",
            crate::APP.bin_name,
            read.env,
            read.account.map(|s| format!(" --account {s}")).unwrap_or_default(),
            read.deployment,
            read.reason
        )
        .ok()?;
    }
    Some(())
}

pub(super) fn render(read: &Read, body: &[u8]) -> Option<Reply> {
    match read.operation {
        "nodes" => decode(read, body, directory),
        "observations" | "incidents" => decode(read, body, page),
        "observation" | "incident" => decode(read, body, evidence),
        "operation_examples" => decode(read, body, examples),
        _ => None,
    }
}

fn decode<T: DeserializeOwned + Serialize>(
    read: &Read,
    body: &[u8],
    write_data: fn(&T, &Read, &mut String) -> Option<()>,
) -> Option<Reply> {
    if body.len() > MAX_BYTES as usize {
        return None;
    }
    let v: Envelope<T> = serde_json::from_slice(body).ok()?;
    if v.version != 1
        || !v.ok
        || v.profile != "production"
        || (v.schema.as_str(), v.redaction.as_str()) != contract(read.operation)
        || v.operation != read.operation
        || v.deployment != read.deployment
        || v.runtime_id.as_deref() != read.node
        || !handle(&v.request_id, "req_")
        || !utc(&v.captured_at)
        || !utc(&v.as_of)
        || v.duration_ms > 2000
        || !v.coverage.valid(read, &v.status)
        || !v.omitted.iter().all(|s| label(s))
        || v.next_cursor
            .as_deref()
            .is_some_and(|s| read.operation == "nodes" || read.id.is_some() || !token(s))
    {
        return None;
    }
    // Preserve absent optional fields and explicit nulls without accepting serde's
    // positional array representation of structs.
    let envelope: Value = serde_json::from_slice(body).ok()?;
    if (read.operation == "nodes"
        && ((envelope["data"]["partial"] == true && v.coverage.complete)
            || (envelope["data"]["truncated"] == true && !v.coverage.truncated)))
        || envelope.get("runtime_id").is_none()
        || envelope.get("next_cursor").is_none()
        || !same_shape(&envelope, &serde_json::to_value(&v).ok()?)
    {
        return None;
    }
    let mut human = format!(
        "{}  {}  {}  as of {}\n",
        v.deployment, v.operation, v.status, v.as_of
    );
    if let Some(boot) = &v.runtime_id {
        writeln!(human, "node {boot}").ok()?;
    }
    write_data(&v.data, read, &mut human)?;
    if v.coverage.truncated {
        writeln!(human, "truncated").ok()?;
    }
    if let Some(sources) = &v.coverage.sources {
        writeln!(
            human,
            "coverage  liveview {}  db {}  trace {}",
            sources.liveview.as_deref().unwrap_or("unknown"),
            sources.db.as_deref().unwrap_or("unknown"),
            sources.trace.as_deref().unwrap_or("unknown")
        )
        .ok()?;
    }
    for gap in &v.coverage.gaps {
        writeln!(
            human,
            "gap {}  {}  omitted {}",
            gap.code,
            gap.source.as_deref().unwrap_or(""),
            number(gap.omitted)
        )
        .ok()?;
    }
    if read.window.is_some() && !v.coverage.complete {
        writeln!(human, "Coverage has gaps, so examples may be missing.").ok()?;
    }
    if !v.omitted.is_empty() {
        writeln!(human, "omitted {}", v.omitted.join(", ")).ok()?;
    }
    if let Some(cursor) = v.next_cursor {
        writeln!(human, "next_cursor {cursor}").ok()?;
        if read.window.is_some() {
            writeln!(
                human,
                "Next page: repeat with the same options and --cursor."
            )
            .ok()?;
        }
    }
    Some(Reply { envelope, human })
}

fn same_shape(raw: &Value, typed: &Value) -> bool {
    match (raw, typed) {
        (Value::Object(a), Value::Object(b)) => a
            .iter()
            .all(|(k, v)| b.get(k).is_some_and(|t| same_shape(v, t))),
        (Value::Array(a), Value::Array(b)) => {
            a.len() == b.len() && a.iter().zip(b).all(|(v, t)| same_shape(v, t))
        }
        (Value::Number(n), _) => {
            n.as_u64().is_some_and(|v| v <= 9_007_199_254_740_991) && raw == typed
        }
        _ => raw == typed,
    }
}
