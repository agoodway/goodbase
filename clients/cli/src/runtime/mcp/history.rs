//! Closed projections for the local history feature. Never echo an unvalidated peer value.
use serde_json::Value;

fn keys(v: &Value, names: &str) -> bool {
    v.as_object().is_some_and(|m| {
        m.len() == names.split_whitespace().count()
            && names.split_whitespace().all(|k| m.contains_key(k))
    })
}
fn label(v: &Value) -> bool {
    v.as_str()
        .is_some_and(|s| !s.is_empty() && s.len() <= 256 && !s.chars().any(char::is_control))
}
fn at(v: &Value) -> bool {
    v.as_str().is_some_and(|s| {
        s.ends_with('Z') && s.len() <= 27 && chrono::DateTime::parse_from_rfc3339(s).is_ok()
    })
}
fn count(v: &Value) -> bool {
    v.is_null() || v.is_u64()
}
fn coverage(v: &Value) -> bool {
    keys(v, "partial dropped overwritten evicted gaps")
        && v["partial"].is_boolean()
        && count(&v["dropped"])
        && count(&v["overwritten"])
        && count(&v["evicted"])
        && v["gaps"].as_array().is_some_and(|a| {
            a.len() <= 8
                && a.iter().all(|gap| {
                    matches!(
                        gap.as_str(),
                        Some(
                            "dropped"
                                | "overwritten"
                                | "evicted"
                                | "clock_regression"
                                | "before_missing"
                                | "after_missing"
                                | "byte_limit"
                                | "unavailable"
                        )
                    )
                })
        })
}
fn record(v: &Value, src: &str) -> bool {
    let prefix = match src {
        "logger" => "l_",
        "debug" => "d_",
        "telemetry" => "t_",
        _ => return false,
    };
    if !keys(
        v,
        "id source at level event message correlation_id fields truncated",
    ) || v["source"] != src
        || !label(&v["id"])
        || !v["id"].as_str().unwrap().starts_with(prefix)
        || !at(&v["at"])
        || !v["truncated"].is_boolean()
        || !label(&v["event"])
        || !(v["correlation_id"].is_null() || label(&v["correlation_id"]))
        || !(v["level"].is_null()
            || matches!(
                v["level"].as_str(),
                Some(
                    "debug"
                        | "info"
                        | "notice"
                        | "warning"
                        | "error"
                        | "critical"
                        | "alert"
                        | "emergency"
                )
            ))
    {
        return false;
    }
    let Some(fields) = v["fields"].as_object() else {
        return false;
    };
    let allowed = match src {
        "logger" => {
            return fields.is_empty()
                && v["event"] == "logger.message"
                && v["message"].as_str().is_some_and(|s| s.len() <= 2048);
        }
        "debug" => return fields.is_empty() && v["message"].is_null(),
        _ => match v["event"].as_str().unwrap() {
            "phoenix.router_dispatch.stop" => "duration_us route status",
            "phoenix.router_dispatch.exception"
            | "phoenix.live_view.mount.exception"
            | "phoenix.live_view.handle_params.exception"
            | "phoenix.live_view.handle_event.exception"
            | "phoenix.live_component.handle_event.exception"
            | "goodbase.jobs.perform.exception"
            | "pgflow.worker.task.exception"
            | "phoenix.live_view.mount.stop"
            | "phoenix.live_view.handle_params.stop"
            | "phoenix.live_view.handle_event.stop"
            | "phoenix.live_component.handle_event.stop" => "duration_us",
            "goodbase.repo.query" => "duration_us source operation",
            "goodbase.jobs.enqueue" => "job",
            "goodbase.jobs.perform.stop" | "pgflow.worker.task.stop" => "duration_us job",
            _ => return false,
        },
    };
    v["message"].is_null()
        && fields.iter().all(|(k, x)| {
            allowed.split_whitespace().any(|key| key == k)
                && (x.is_null() || x.is_u64() || label(x))
        })
}
fn source_status(s: &Value) -> bool {
    keys(
        s,
        "source available writer_enabled events oldest_at dropped overwritten evicted",
    ) && matches!(s["source"].as_str(), Some("logger" | "debug" | "telemetry"))
        && s["available"].is_boolean()
        && (s["writer_enabled"].is_boolean() || s["writer_enabled"].is_null())
        && s["events"].as_array().is_some_and(|e| e.iter().all(label))
        && (s["oldest_at"].is_null() || at(&s["oldest_at"]))
        && count(&s["dropped"])
        && count(&s["overwritten"])
        && count(&s["evicted"])
}

pub(super) fn validate(op: &str, p: &Value, d: &Value) -> bool {
    let src = p["source"].as_str().unwrap_or("");
    let one = |v: &Value| record(v, src);
    let rows = |k: &str, max: u64| {
        d[k].as_array()
            .is_some_and(|a| a.len() as u64 <= max && a.iter().all(one))
    };
    if op != "history.status"
        && (d["source"] != src || !matches!(src, "debug" | "logger" | "telemetry"))
    {
        return false;
    }
    match op {
        "history.status" => {
            keys(d, "sources")
                && d["sources"]
                    .as_array()
                    .is_some_and(|a| a.len() <= 3 && a.iter().all(source_status))
        }
        "history.page" => {
            keys(d, "source records coverage next_cursor")
                && rows("records", p["limit"].as_u64().unwrap_or(20))
                && coverage(&d["coverage"])
                && (d["next_cursor"].is_null()
                    || d["next_cursor"]
                        .as_str()
                        .is_some_and(|s| !s.is_empty() && s.len() <= 2048))
        }
        "history.get" => {
            keys(d, "source record")
                && (d["record"].is_null() || one(&d["record"]) && d["record"]["id"] == p["id"])
        }
        "history.context" => {
            keys(
                d,
                "source anchor before after before_count after_count coverage",
            ) && coverage(&d["coverage"])
                && (d["anchor"].is_null() || one(&d["anchor"]) && d["anchor"]["id"] == p["anchor"])
                && ["before", "after"].iter().all(|k| {
                    rows(k, p[k].as_u64().unwrap_or(0))
                        && d[format!("{k}_count")] == d[k].as_array().unwrap().len()
                })
        }
        _ => false,
    }
}
#[test]
fn shared_projections() {
    let root = std::path::Path::new("../../app/apps/goodbase_runtime/test/fixtures/history_v1");
    if !root.exists() {
        return;
    }
    for (file, ok) in [("valid", true), ("invalid", false)] {
        let pairs: Value =
            serde_json::from_slice(&std::fs::read(root.join(format!("{file}.json"))).unwrap())
                .unwrap();
        for (id, v) in pairs.as_object().unwrap() {
            if id == "wrong_target" || v["response"]["ok"] != true {
                continue;
            }
            let req = &v["request"];
            assert_eq!(
                validate(
                    req["operation"].as_str().unwrap(),
                    &req["params"],
                    &v["response"]["data"]
                ),
                ok,
                "{id}"
            );
        }
    }
}
