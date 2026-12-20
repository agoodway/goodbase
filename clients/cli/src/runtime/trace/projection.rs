use super::request::{mfa, observation_epoch, token};
use crate::runtime::local::{fields, handle};
use chrono::{DateTime, SecondsFormat};
use serde_json::Value;

const HEADER: &[&str] = &[
    "schema",
    "capture",
    "redaction",
    "backend",
    "observation_id",
    "epoch",
    "runtime_id",
    "view_id",
    "process_id",
    "request_id",
    "duration_ms",
    "event_bytes",
    "max_bytes",
    "effective_max_events",
    "max_events",
    "excluded",
    "definitions",
    "mfas",
    "gaps",
];
const STATUS: &[&str] = &[
    "trace_id",
    "state",
    "cleanup",
    "reason",
    "armed_at",
    "armed_mono_us",
    "deadline_mono_us",
    "cutoff_mono_us",
    "disarmed_mono_us",
    "last_verified_mono_us",
    "peak_mailbox",
    "stopped_at",
    "counts",
    "coverage",
];
const PAGE: &[&str] = &["events", "next_cursor"];

pub(super) fn validate(op: &str, p: &Value, runtime: &str, data: &mut Value) -> bool {
    let mut keys = HEADER.to_vec();
    if op != "trace.plan" {
        keys.extend(STATUS);
    }
    if op == "trace.read" {
        keys.extend(PAGE);
    }
    if !fields(data, &keys) || data["runtime_id"] != runtime || !header(data) || !definitions(data)
    {
        return false;
    }
    if matches!(op, "trace.plan" | "trace.start") {
        if !matches_scope(data, p) {
            return false;
        }
    } else if data["trace_id"] != p["trace_id"] {
        return false;
    }
    if op == "trace.plan" {
        return data["request_id"].is_null();
    }
    let defs = rows(&data["definitions"]).len();
    status(data, defs)
        && (op != "trace.read" || page(data, defs, p["limit"].as_u64().unwrap_or(25)))
}

fn rows(v: &Value) -> &[Value] {
    v.as_array().map_or(&[], Vec::as_slice)
}

fn id(v: &Value, prefix: &str) -> bool {
    v.as_str().is_some_and(|s| handle(s, prefix))
}

fn count(v: &Value) -> bool {
    matches!(v.as_u64(), Some(0..=9_007_199_254_740_991))
}

fn time(v: &Value) -> bool {
    v.as_str().is_some_and(|s| {
        s.len() == 27
            && s.ends_with('Z')
            && DateTime::parse_from_rfc3339(s).is_ok_and(|dt| {
                dt.timestamp_subsec_nanos() < 1_000_000_000
                    && dt.to_rfc3339_opts(SecondsFormat::Micros, true) == s
            })
    })
}

fn header(d: &mut Value) -> bool {
    let Some(epoch) = d["observation_id"].as_str().and_then(observation_epoch) else {
        return false;
    };
    let Some(max @ 1..=500) = d["max_events"].as_u64() else {
        return false;
    };
    d["schema"] == "beam_trace.v1"
        && d["capture"] == "call_arity"
        && d["redaction"] == "metadata_only"
        && d["backend"] == "otp_session"
        && d["epoch"] == format!("ep_{epoch}")
        && id(&d["process_id"], "pr_")
        && (d["view_id"].is_null() || id(&d["view_id"], "lv_"))
        && matches!(d["duration_ms"].as_u64(), Some(100..=15000))
        && d["event_bytes"] == 1024
        && d["max_bytes"] == 262144
        && d["effective_max_events"] == max.min(256)
        && d["excluded"].as_object().is_some_and(|m| {
            m.iter().all(|(k, v)| {
                matches!(
                    k.as_str(),
                    "native" | "macro" | "compiler" | "unsupported" | "generated"
                ) && count(v)
            })
        })
        && d["gaps"]
            .as_array_mut()
            .is_some_and(|rows| rows.len() <= 4 && rows.iter_mut().all(gap))
}

fn matches_scope(d: &Value, p: &Value) -> bool {
    if d["observation_id"] != p["observation_id"]
        || d["request_id"] != p["request_id"]
        || d["view_id"] != p["view_id"]
        || (!p["process_id"].is_null() && d["process_id"] != p["process_id"])
        || d["duration_ms"] != p["duration_ms"].as_u64().unwrap_or(5000)
        || d["max_events"] != p["max_events"].as_u64().unwrap_or(100)
    {
        return false;
    }
    let modules = rows(&p["modules"]);
    let exact = rows(&p["mfas"]);
    let labels = rows(&d["mfas"]);
    let owner = |label: &Value, module: &Value| {
        label
            .as_str()
            .and_then(|s| s.rsplit_once('.'))
            .is_some_and(|(name, _)| module == name)
    };
    exact.iter().all(|m| labels.contains(m))
        && modules
            .iter()
            .all(|m| labels.iter().any(|label| owner(label, m)))
        && labels
            .iter()
            .all(|label| exact.contains(label) || modules.iter().any(|m| owner(label, m)))
}

fn definitions(d: &mut Value) -> bool {
    let Some(defs) = d["definitions"].as_array_mut() else {
        return false;
    };
    if !(1..=16).contains(&defs.len())
        || !defs.iter_mut().enumerate().all(|(i, row)| {
            fields(row, &["id", "mfa", "code_id", "source"])
                && row["id"] == format!("d{}", i + 1)
                && row["mfa"].as_str().is_some_and(mfa)
                && id(&row["code_id"], "code_")
                && (row["source"].is_null() || source(&mut row["source"]))
        })
    {
        return false;
    }
    let Some(labels) = d["mfas"].as_array() else {
        return false;
    };
    labels
        .iter()
        .eq(rows(&d["definitions"]).iter().map(|row| &row["mfa"]))
        && labels.windows(2).all(|p| p[0].as_str() < p[1].as_str())
}

fn source(s: &mut Value) -> bool {
    fields(s, &["kind", "workspace", "line", "path"])
        && matches!(
            s["kind"].as_str(),
            Some("definition" | "compiled_definition")
        )
        && matches!(
            s["workspace"].as_str(),
            Some("verified" | "workspace_unverified")
        )
        && matches!(s["line"].as_u64(), Some(1..=2147483647))
        && s["path"].as_str().is_some_and(|path| {
            let Some((app, file)) = path
                .strip_prefix("app/apps/")
                .and_then(|s| s.split_once("/lib/"))
            else {
                return false;
            };
            path.len() <= 256
                && !path.contains("..")
                && !app.is_empty()
                && app.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_')
                && file.len() > 3
                && file.ends_with(".ex")
                && file
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || b"_./-".contains(&b))
        })
}

fn reason(s: &str) -> bool {
    matches!(
        s,
        "requested"
            | "deadline"
            | "observation_closed"
            | "event_limit"
            | "byte_limit"
            | "rate_limit"
            | "mailbox_pressure"
            | "sink_backpressure"
            | "target_exit"
            | "target_gone"
            | "code_changed"
            | "collector_down"
            | "writer_down"
            | "owner_down"
            | "protocol_error"
            | "drain_timeout"
            | "recorder_reset"
            | "cleanup_unconfirmed"
            | "tracer_conflict"
            | "unsupported_otp"
            | "invalid_selector"
    )
}

fn gap(g: &mut Value) -> bool {
    fields(g, &["dimension", "reason", "first_mono_us", "last_mono_us"])
        && matches!(
            g["dimension"].as_str(),
            Some("capture" | "retention" | "source" | "correlation")
        )
        && g["reason"].as_str().is_some_and(|r| {
            reason(r)
                || matches!(
                    r,
                    "source_unavailable" | "correlation_unavailable" | "history_evicted"
                )
        })
        && ["first_mono_us", "last_mono_us"]
            .iter()
            .all(|k| g[k].is_null() || count(&g[k]))
}

fn status(d: &mut Value, defs: usize) -> bool {
    let Some(cap) = d["effective_max_events"].as_u64() else {
        return false;
    };
    id(&d["trace_id"], "tr_")
        && d["request_id"].as_str().is_some_and(|s| token(s, false))
        && ["armed_at", "stopped_at"]
            .iter()
            .all(|k| d[k].is_null() || time(&d[k]))
        && [
            "armed_mono_us",
            "deadline_mono_us",
            "cutoff_mono_us",
            "disarmed_mono_us",
            "last_verified_mono_us",
            "peak_mailbox",
        ]
        .iter()
        .all(|k| d[k].is_null() || count(&d[k]))
        && counters(&mut d["counts"], defs, cap)
        && lifecycle(d)
}

fn counters(c: &mut Value, defs: usize, cap: u64) -> bool {
    if !fields(
        c,
        &[
            "accepted",
            "committed",
            "known_dropped",
            "evicted",
            "unknown_loss",
            "by_definition",
        ],
    ) || !c["unknown_loss"].is_boolean()
        || !["accepted", "committed", "known_dropped", "evicted"]
            .iter()
            .all(|k| c[k].is_null() || matches!(c[k].as_u64(), Some(0..=500)))
    {
        return false;
    }
    if c["by_definition"].is_null() {
        return c["committed"].is_null() && c["unknown_loss"] == true;
    }
    let Some(map) = c["by_definition"].as_object() else {
        return false;
    };
    let mut total = 0;
    for i in 1..=defs {
        let Some(n @ 0..=500) = map.get(&format!("d{i}")).and_then(Value::as_u64) else {
            return false;
        };
        total += n;
    }
    map.len() == defs && c["committed"] == total && total <= cap
}

fn lifecycle(d: &Value) -> bool {
    match d["state"].as_str() {
        Some("starting" | "active" | "stopping") => {
            d["coverage"] == "pending" && d["cleanup"] == "pending" && d["reason"].is_null()
        }
        Some("stopped") if d["coverage"] == "complete_in_scope" => {
            d["cleanup"] == "confirmed"
                && matches!(
                    d["reason"].as_str(),
                    Some("deadline" | "requested" | "observation_closed")
                )
                && d["counts"]["unknown_loss"] == false
                && d["counts"]["accepted"] == d["counts"]["committed"]
        }
        Some("stopped" | "failed") => {
            matches!(d["coverage"].as_str(), Some("partial" | "unavailable"))
                && matches!(
                    d["cleanup"].as_str(),
                    Some("confirmed" | "cleanup_unconfirmed")
                )
                && d["reason"].as_str().is_some_and(reason)
        }
        _ => false,
    }
}

fn page(d: &mut Value, defs: usize, limit: u64) -> bool {
    let eligible = d["view_id"].is_string() && d["coverage"] == "complete_in_scope";
    (d["next_cursor"].is_null() || d["next_cursor"].as_str().is_some_and(|s| token(s, true)))
        && d["events"].as_array_mut().is_some_and(|rows| {
            rows.len() as u64 <= limit
                && rows.iter_mut().all(|e| {
                    fields(
                        e,
                        &[
                            "event_id",
                            "seq",
                            "kind",
                            "phase",
                            "evidence",
                            "overlap_span_id",
                            "trace_seq",
                            "definition_id",
                            "mono_us",
                            "at",
                        ],
                    ) && id(&e["event_id"], "ev_")
                        && e["seq"].as_str().is_some_and(|s| {
                            (1..=19).contains(&s.len())
                                && !s.starts_with('0')
                                && s.bytes().all(|b| b.is_ascii_digit())
                        })
                        && e["kind"] == "beam.call"
                        && e["phase"] == "point"
                        && e["evidence"] == "unlinked"
                        && (e["overlap_span_id"].is_null()
                            || (eligible && id(&e["overlap_span_id"], "sp_")))
                        && matches!(e["trace_seq"].as_u64(), Some(1..=500))
                        && (1..=defs).any(|i| e["definition_id"] == format!("d{i}"))
                        && count(&e["mono_us"])
                        && time(&e["at"])
                })
        })
}
