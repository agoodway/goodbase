use crate::runtime::Reply;
use serde_json::Value;
use std::fmt::Write;

pub(super) fn human(reply: &mut Reply) {
    let e = &reply.envelope;
    let out = &mut reply.human;
    let error = &e["error"];
    if !error.is_null() {
        let _ = write!(out, " ({})", text(&error["code"]));
        if let (Some(matched), Some(limit)) = (error["matched"].as_u64(), error["limit"].as_u64()) {
            let _ = write!(out, " Matched {matched} functions (limit {limit}).");
        }
        return;
    }
    let d = &e["data"];
    out.clear();
    let response = if e["coverage"]["complete"] == true {
        "complete"
    } else {
        "partial"
    };
    let _ = writeln!(
        out,
        "{}  {}  {}  response {response}",
        text(&e["operation"]),
        text(&e["runtime_id"]),
        text(&e["captured_at"])
    );
    for gap in rows(&e["coverage"]["gaps"]) {
        let _ = writeln!(out, "  omitted  {gap}");
    }
    if let Some(id) = d["trace_id"].as_str() {
        let _ = writeln!(
            out,
            "{id}  {}  coverage {}  cleanup {}  reason {}",
            text(&d["state"]),
            text(&d["coverage"]),
            text(&d["cleanup"]),
            text(&d["reason"])
        );
        let _ = writeln!(out, "request_id  {}", text(&d["request_id"]));
        let _ = writeln!(out, "counts  {}", d["counts"]);
        let _ = writeln!(
            out,
            "armed {}  stopped {}",
            text(&d["armed_at"]),
            text(&d["stopped_at"])
        );
        let _ = writeln!(
            out,
            "mono_us  armed {}  deadline {}  last verified {}  cutoff {}  disarmed {}",
            d["armed_mono_us"],
            d["deadline_mono_us"],
            d["last_verified_mono_us"],
            d["cutoff_mono_us"],
            d["disarmed_mono_us"]
        );
        let _ = writeln!(out, "peak_mailbox  {}", d["peak_mailbox"]);
    }
    let _ = writeln!(
        out,
        "observation {}  process {}  view {}",
        text(&d["observation_id"]),
        text(&d["process_id"]),
        text(&d["view_id"])
    );
    let _ = writeln!(
        out,
        "{} ms  max_events {}  effective_max_events {}  event_bytes {}  max_bytes {}",
        d["duration_ms"],
        d["max_events"],
        d["effective_max_events"],
        d["event_bytes"],
        d["max_bytes"]
    );
    for gap in rows(&d["gaps"]) {
        let _ = writeln!(
            out,
            "gap  {}  {}  mono_us {} to {}",
            text(&gap["dimension"]),
            text(&gap["reason"]),
            gap["first_mono_us"],
            gap["last_mono_us"]
        );
    }
    let _ = writeln!(
        out,
        "{}  {}  {}  excluded {}",
        text(&d["capture"]),
        text(&d["backend"]),
        text(&d["redaction"]),
        d["excluded"]
    );
    for def in rows(&d["definitions"]) {
        let _ = writeln!(
            out,
            "  {}  {}  {}  source {}",
            text(&def["id"]),
            text(&def["mfa"]),
            text(&def["code_id"]),
            def["source"]
        );
    }
    if let Some(events) = d["events"].as_array() {
        let _ = writeln!(out, "page entries  {}", events.len());
        for event in events {
            let _ = writeln!(
                out,
                "  {}  mono_us {}  {}  {}  trace_seq {}  seq {}  {}  {}",
                text(&event["at"]),
                event["mono_us"],
                text(&event["kind"]),
                text(&event["definition_id"]),
                event["trace_seq"],
                text(&event["seq"]),
                text(&event["event_id"]),
                text(&event["evidence"])
            );
            if let Some(span) = event["overlap_span_id"].as_str() {
                let _ = writeln!(out, "    overlap_span_id  {span}");
            }
        }
        let _ = writeln!(out, "next_cursor  {}", text(&d["next_cursor"]));
    }
}

fn rows(value: &Value) -> &[Value] {
    value.as_array().map_or(&[], Vec::as_slice)
}

fn text(value: &Value) -> &str {
    value.as_str().unwrap_or("null")
}
