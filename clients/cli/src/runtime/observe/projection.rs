mod event;

use super::request::{label, observation_epoch, token};
use crate::runtime::local::{fields, handle};
use chrono::DateTime;
pub(super) use event::public_kind;
use serde_json::Value;

fn project(value: &mut Value, required: &[&str], optional: &[&str]) -> bool {
    let Some(map) = value.as_object_mut() else {
        return false;
    };
    map.retain(|k, _| required.contains(&k.as_str()) || optional.contains(&k.as_str()));
    required.iter().all(|key| map.contains_key(*key))
}

fn id(value: &Value, prefix: &str) -> bool {
    value.as_str().is_some_and(|s| handle(s, prefix))
}

fn seq(value: &Value) -> Option<u64> {
    let s = value.as_str()?;
    let n = s.parse::<u64>().ok()?;
    (n <= i64::MAX as u64 && n.to_string() == s).then_some(n)
}

fn code(s: &str) -> bool {
    (1..=96).contains(&s.len())
        && s.bytes()
            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'_')
}

fn codes(value: &Value) -> bool {
    value
        .as_array()
        .is_some_and(|rows| rows.len() <= 64 && rows.iter().all(|v| v.as_str().is_some_and(code)))
}

fn counters(value: &Value) -> bool {
    value
        .as_object()
        .is_some_and(|map| map.len() <= 128 && map.iter().all(|(k, v)| code(k) && v.is_u64()))
}

fn losses(value: &mut Value) -> bool {
    if let Some(rows) = value.as_array_mut() {
        return rows.len() <= 128
            && rows.iter_mut().all(|r| {
                fields(r, &["family", "reason", "count"])
                    && r["family"].as_str().is_some_and(code)
                    && r["reason"].as_str().is_some_and(code)
                    && r["count"].is_u64()
            });
    }
    counters(value)
        || value
            .as_object()
            .is_some_and(|m| m.len() <= 16 && m.iter().all(|(k, v)| code(k) && counters(v)))
}

fn status(data: &mut Value) -> bool {
    project(
        data,
        &[
            "schema",
            "epoch",
            "anchor_utc",
            "enabled",
            "oldest_seq",
            "latest_seq",
            "losses",
            "limits",
            "occupancy",
        ],
        &[
            "disabled",
            "health",
            "wrapper_coverage",
            "intervals",
            "evicted_through",
            "oldest_us",
            "mono_us",
        ],
    ) && data["anchor_utc"].as_str().is_some_and(|s| {
        s.ends_with('Z') && s.len() <= 27 && DateTime::parse_from_rfc3339(s).is_ok()
    }) && (codes(&data["enabled"]) || data["enabled"].is_boolean())
        && data.get("disabled").is_none_or(codes)
        && ["health", "wrapper_coverage"].iter().all(|k| {
            data.get(k)
                .is_none_or(|v| v.as_str().is_some_and(code) || v.is_boolean() || codes(v))
        })
        && (data["oldest_seq"].is_null() || seq(&data["oldest_seq"]).is_some())
        && seq(&data["latest_seq"]).is_some()
        && data.get("evicted_through").is_none_or(|v| seq(v).is_some())
        && (data["oldest_us"].is_null() || data["oldest_us"].is_u64())
        && data.get("mono_us").is_none_or(Value::is_u64)
        && data.get("intervals").is_none_or(|v| {
            v.as_object().is_some_and(|intervals| {
                intervals.len() <= 8
                    && intervals.iter().all(|(family, pair)| {
                        code(family)
                            && pair
                                .as_array()
                                .is_some_and(|row| row.len() == 2 && row.iter().all(Value::is_u64))
                    })
            })
        })
        && losses(&mut data["losses"])
        && counters(&data["limits"])
        && counters(&data["occupancy"])
}

fn coverage(c: &mut Value) -> bool {
    fields(
        c,
        &[
            "state",
            "policy",
            "enabled",
            "disabled",
            "limitations",
            "gaps",
            "trace",
        ],
    ) && matches!(
        c["state"].as_str(),
        Some("partial" | "pending" | "unknown" | "covered")
    ) && c["policy"] == "local-v1"
        && matches!(c["trace"].as_str(), Some("clear" | "active" | "unknown"))
        && ["enabled", "disabled", "limitations"]
            .iter()
            .all(|k| codes(&c[k]))
        && c["gaps"].as_array_mut().is_some_and(|rows| {
            rows.iter_mut().all(|g| {
                project(
                    g,
                    &["family", "reason", "scope", "impact", "count"],
                    &["interval_us"],
                ) && g["family"].as_str().is_some_and(code)
                    && g["reason"].as_str().is_some_and(code)
                    && matches!(g["scope"].as_str(), Some("node" | "cut" | "root"))
                    && matches!(g["impact"].as_str(), Some("known" | "possible" | "unknown"))
                    && (g["count"].is_null() || g["count"].is_u64())
                    && g.get("interval_us").is_none_or(|v| {
                        v.as_array()
                            .is_some_and(|a| a.len() == 2 && a.iter().all(Value::is_u64))
                    })
            })
        })
}

fn bounds(b: &mut Value) -> bool {
    fields(
        b,
        &[
            "after_seq",
            "through_seq",
            "stop_seq",
            "open_us",
            "close_us",
            "seal_us",
        ],
    ) && seq(&b["after_seq"])
        .zip(seq(&b["through_seq"]))
        .is_some_and(|(a, z)| a <= z)
        && (b["stop_seq"].is_null() || seq(&b["stop_seq"]).is_some())
        && b["open_us"].is_u64()
        && (b["close_us"].is_null() || b["close_us"].is_u64())
        && (b["seal_us"].is_null() || b["seal_us"].is_u64())
}

fn selector(sel: &mut Value, params: &Value) -> bool {
    match sel["mode"].as_str() {
        Some("window") => fields(sel, &["mode"]) && params.get("tab").is_none(),
        Some("next_event") => {
            fields(sel, &["mode", "view", "view_id", "event"])
                && params.get("window").is_none()
                && id(&sel["view_id"], "lv_")
                && ["view", "event"].iter().all(|k| {
                    sel[k].as_str().is_some_and(label) && params.get(k).is_none_or(|v| *v == sel[k])
                })
        }
        _ => false,
    }
}

const SESSION: &[&str] = &[
    "observation_id",
    "state",
    "root_id",
    "root_event_id",
    "selector",
    "bounds",
    "revision",
    "expires_us",
    "grace_ms",
];
const PAGE: &[&str] = &["events", "examined", "snapshot", "next_cursor"];

fn session(d: &mut Value, params: &Value) -> bool {
    d["observation_id"].as_str().and_then(observation_epoch)
        == d["epoch"].as_str().and_then(|s| s.strip_prefix("ep_"))
        && params
            .get("observation_id")
            .is_none_or(|v| *v == d["observation_id"])
        && matches!(d["state"].as_str(), Some("open" | "draining" | "sealed"))
        && (d["root_id"].is_null() || id(&d["root_id"], "root_"))
        && (d["root_event_id"].is_null() || id(&d["root_event_id"], "ev_"))
        && (d["revision"].is_null() || id(&d["revision"], "rev_"))
        && d["expires_us"].is_u64()
        && matches!(d["grace_ms"].as_u64(), Some(0..=5000))
        && selector(&mut d["selector"], params)
        && bounds(&mut d["bounds"])
        && d.get("match").is_none_or(|m| {
            matches!(
                m.as_str(),
                Some("window" | "armed" | "claimed" | "no_match" | "target_lost")
            )
        })
}

fn page(d: &mut Value, params: &Value) -> bool {
    let Some(examined @ 0..=2000) = d["examined"].as_u64() else {
        return false;
    };
    if !d["snapshot"].as_str().is_some_and(token)
        || !(d["next_cursor"].is_null() || d["next_cursor"].as_str().is_some_and(token))
    {
        return false;
    }
    let mut previous = seq(&d["bounds"]["after_seq"]).unwrap_or(0);
    let through = seq(&d["bounds"]["through_seq"]).unwrap_or(u64::MAX);
    let targeted = d["selector"]["mode"] == "next_event";
    let root = d["root_id"].clone();
    let limit = params["limit"].as_u64().unwrap_or(50).min(examined);
    d["events"].as_array_mut().is_some_and(|rows| {
        rows.len() as u64 <= limit
            && rows.iter_mut().all(|row| {
                let Some(n) = seq(&row["seq"]) else {
                    return false;
                };
                let ordered = n > previous && n <= through;
                previous = n;
                ordered
                    && (!targeted || (!root.is_null() && row["root_id"] == root))
                    && params.get("root").is_none_or(|v| *v == row["root_id"])
                    && params.get("kind").is_none_or(|v| *v == row["kind"])
                    && event::validate(row)
            })
    })
}

pub(super) fn validate(op: &str, params: &Value, data: &mut Value) -> bool {
    if data["schema"] != "observation.v1" || !id(&data["epoch"], "ep_") {
        return false;
    }
    if op == "observe.status" {
        return status(data);
    }
    let recent = op == "observe.recent";
    let paged = recent || op == "observe.events";
    let mut required = vec!["schema", "epoch", "coverage"];
    if !recent {
        required.extend(SESSION);
    } else if data.get("since_ms").is_some() {
        if data["since_ms"] != params["since_ms"] {
            return false;
        }
        required.push("since_ms");
    }
    if paged {
        required.extend(PAGE);
    }
    let optional = if recent {
        ["missing", "bounds"]
    } else {
        ["missing", "match"]
    };
    project(data, &required, &optional)
        && coverage(&mut data["coverage"])
        && (data["missing"].is_null()
            || data["missing"]
                .as_array()
                .is_some_and(|a| a.len() == 2 && a.iter().all(|v| seq(v).is_some())))
        && (if recent {
            data.get_mut("bounds").is_none_or(bounds)
        } else {
            session(data, params)
        })
        && (!paged || page(data, params))
}
