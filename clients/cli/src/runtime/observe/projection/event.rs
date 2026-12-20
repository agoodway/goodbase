use super::{id, label, project, seq};
use chrono::{DateTime, SecondsFormat};
use serde_json::Value;

const POINTS: &[&str] = &["db.query", "domain.event", "job.enqueue", "job.signal"];
const SPANS: &[&str] = &[
    "http.request",
    "lv.mount",
    "lv.params",
    "lv.event",
    "lv.component_event",
    "lv.render",
    "lv.component_update",
    "async.work",
    "job.perform",
];

pub(in crate::runtime::observe) fn public_kind(kind: &str) -> bool {
    POINTS.contains(&kind) || SPANS.contains(&kind)
}

pub(super) fn validate(row: &mut Value) -> bool {
    if !project(
        row,
        &[
            "seq",
            "emitter_id",
            "emitter_seq",
            "event_id",
            "span_id",
            "kind",
            "phase",
            "at",
            "mono_us",
            "evidence",
            "attrs",
        ],
        &[
            "root_id",
            "parent_span_id",
            "view_id",
            "run_id",
            "duration_us",
            "late",
            "flags",
        ],
    ) {
        return false;
    }
    let Some(&kind) = POINTS.iter().chain(SPANS).find(|&&k| row["kind"] == k) else {
        return false;
    };
    let phase = match row["phase"].as_str() {
        Some("point") => POINTS.contains(&kind),
        Some("start") => SPANS.contains(&kind) && row.get("duration_us").is_none(),
        Some("stop" | "exception") => SPANS.contains(&kind),
        _ => false,
    };
    let links = match row["evidence"].as_str() {
        Some("unlinked") => row.get("root_id").is_none() && row.get("parent_span_id").is_none(),
        Some("root") => {
            SPANS.contains(&kind)
                && id(&row["root_id"], "root_")
                && row.get("parent_span_id").is_none()
        }
        Some(evidence) => {
            id(&row["root_id"], "root_")
                && id(&row["parent_span_id"], "sp_")
                && row["span_id"] != row["parent_span_id"]
                && match evidence {
                    "scoped" => !matches!(kind, "job.signal" | "job.perform" | "async.work"),
                    "enqueue_run" => kind == "job.perform" && row.get("run_id").is_some(),
                    "propagated" => kind == "async.work",
                    _ => false,
                }
        }
        None => false,
    };
    phase
        && links
        && id(&row["event_id"], "ev_")
        && id(&row["span_id"], "sp_")
        && id(&row["emitter_id"], "em_")
        && seq(&row["emitter_seq"]).is_some_and(|n| n > 0)
        && row.get("view_id").is_none_or(|v| id(v, "lv_"))
        && row.get("run_id").is_none_or(|v| id(v, "run_"))
        && row["mono_us"].is_u64()
        && row.get("duration_us").is_none_or(Value::is_u64)
        && row.get("late").is_none_or(Value::is_boolean)
        && row["at"].as_str().is_some_and(|s| {
            s.len() == 27
                && DateTime::parse_from_rfc3339(s)
                    .is_ok_and(|dt| dt.to_rfc3339_opts(SecondsFormat::Micros, true) == s)
        })
        && row.get("flags").is_none_or(|f| {
            f.as_array().is_some_and(|flags| {
                flags.len() <= 7
                    && flags.iter().all(|flag| {
                        matches!(
                            flag.as_str(),
                            Some(
                                "redacted"
                                    | "label_oversize"
                                    | "context_lost"
                                    | "enqueue_unknown"
                                    | "timing_missing"
                                    | "equality_unavailable"
                                    | "source_stale"
                            )
                        )
                    })
            })
        })
        && attributes(kind, &mut row["attrs"])
}

fn attributes(kind: &str, attrs: &mut Value) -> bool {
    let keys: &[&str] = match kind {
        "http.request" => &["method", "route", "status"],
        "lv.event" | "lv.component_event" => &["view", "component", "connected", "event"],
        "lv.render" => &["view", "component", "connected", "force", "changed"],
        "lv.mount" | "lv.params" | "lv.component_update" => &["view", "component", "connected"],
        "db.query" => &[
            "repo",
            "operation",
            "result",
            "queue_us",
            "query_us",
            "decode_us",
            "idle_us",
        ],
        "domain.event" => &["name", "action", "count"],
        "job.enqueue" => &["job", "result"],
        "job.perform" => &["job", "task_index", "attempt"],
        "job.signal" => &["signal", "task_index"],
        "async.work" => &[],
        _ => return false,
    };
    let required: &[&str] = match kind {
        "db.query" | "job.enqueue" => &["result"],
        "job.signal" => &["signal"],
        _ => &[],
    };
    project(attrs, required, keys)
        && attrs.as_object().is_some_and(|map| {
            map.iter().all(|(k, v)| match k.as_str() {
                "method" => matches!(
                    v.as_str(),
                    Some(
                        "GET"
                            | "HEAD"
                            | "POST"
                            | "PUT"
                            | "PATCH"
                            | "DELETE"
                            | "OPTIONS"
                            | "CONNECT"
                            | "TRACE"
                            | "other"
                    )
                ),
                "status" => matches!(v.as_u64(), Some(100..=599)),
                "connected" | "force" | "changed" => v.is_boolean(),
                "operation" => v.as_str().is_some_and(|s| {
                    matches!(
                        s.to_ascii_uppercase().as_str(),
                        "SELECT"
                            | "INSERT"
                            | "UPDATE"
                            | "DELETE"
                            | "BEGIN"
                            | "COMMIT"
                            | "ROLLBACK"
                            | "SAVEPOINT"
                            | "RELEASE"
                            | "OTHER"
                    )
                }),
                "result" => matches!(v.as_str(), Some("ok" | "error" | "unknown")),
                "signal" => matches!(v.as_str(), Some("start" | "stop" | "exception")),
                "queue_us" | "query_us" | "decode_us" | "idle_us" | "count" | "task_index"
                | "attempt" => v.is_u64(),
                _ => v.as_str().is_some_and(label),
            })
        })
}
