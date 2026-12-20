use super::{contracts::*, search};
use serde_json::{Value, json};
use std::collections::BTreeMap;

pub(super) fn tools() -> Vec<Tool> {
    let mut t = vec![];
    for (name, desc) in [
        (
            "logs_errors",
            "Group error-level records by event on this result page.",
        ),
        (
            "telemetry_summary",
            "Per-event counts and nearest-rank percentiles in microseconds for this page.",
        ),
        (
            "request_timeline",
            "Chronological evidence within one page. Exact correlation_id required.",
        ),
    ] {
        let mut fields = search::FILTERS.to_vec();
        fields.retain(|(k, _)| *k != "context" && !(name == "logs_errors" && *k == "level"));
        if name == "request_timeline" {
            fields
                .iter_mut()
                .find(|v| v.0 == "correlation_id")
                .unwrap()
                .1 = "string!";
        }
        t.push(Tool::new(name, desc, &fields, aggregate));
    }
    for (name, desc) in [
        (
            "queries_slow",
            "Rank query execution time for a sealed invocation. Queue time is separate.",
        ),
        (
            "queries_repeated",
            "Repeated statement groups in the sealed diagnostic report. These are leads, not proof of an N+1.",
        ),
    ] {
        t.push(Tool::new(
            name,
            desc,
            &[
                ("observation", "string!"),
                ("snapshot", "string!"),
                ("focus", "string"),
                ("limit", "integer"),
            ],
            queries,
        ));
    }
    t
}
fn aggregate(name: &str, mut p: Value, ctx: &CallContext) -> ToolResult {
    if name == "logs_errors" {
        p["level"] = json!("error")
    }
    if name == "request_timeline" && p["correlation_id"].as_str().is_none() {
        return Err(INVALID);
    }
    let mut page = search::scan(name, p, ctx)?;
    page["scope"] = json!("page");
    let rows = page["records"].as_array_mut().ok_or(INVALID)?;
    if name == "request_timeline" {
        rows.sort_by_key(|v| {
            v["at"]
                .as_str()
                .and_then(|s| chrono::DateTime::parse_from_rfc3339(s).ok())
        });
    } else {
        let mut groups = BTreeMap::<String, Vec<Value>>::new();
        for r in rows.drain(..) {
            groups
                .entry(r["event"].as_str().ok_or(INVALID)?.into())
                .or_default()
                .push(r);
        }
        page.as_object_mut().unwrap().remove("records");
        page["groups"] = Value::Array(
            groups
                .into_iter()
                .map(|(event, records)| {
                    let ids: Vec<_> = records.iter().map(|r| &r["id"]).collect();
                    let mut group = json!({"event":event,"count":records.len(),"ids":ids});
                    if name == "telemetry_summary" {
                        let mut times: Vec<_> = records
                            .iter()
                            .filter_map(|r| r["fields"]["duration_us"].as_u64())
                            .collect();
                        times.sort_unstable();
                        let rank = |q: usize| {
                            (q * times.len())
                                .div_ceil(100)
                                .checked_sub(1)
                                .map(|i| times[i])
                        };
                        group["duration_us"] = json!({
                            "samples":times.len(),"p50":rank(50),"p95":rank(95),"max":times.last()
                        });
                    }
                    group
                })
                .collect(),
        );
    }
    Ok(page)
}
fn queries(name: &str, p: Value, ctx: &CallContext) -> ToolResult {
    let env = ctx.call("diagnose", p.clone())?;
    let data = &env["data"];
    if p["focus"].is_null() {
        return Ok(
            json!({"select_focus_from":data["invocations"],"coverage":data["coverage"],"truncated":data["truncated"]}),
        );
    }
    let focus = &data["focus"];
    let mut result = json!({"observation":p["observation"],"snapshot":p["snapshot"],"focus":p["focus"],"coverage":data["coverage"],"truncated":data["truncated"]});
    if name == "queries_slow" {
        let mut rows = focus["queries"]
            .as_array()
            .ok_or(ToolError("query_evidence_unavailable"))?
            .clone();
        rows.sort_by_key(|r| std::cmp::Reverse(r["query_us"].as_u64()));
        result["queries"] = json!(rows);
        result["omitted_queries"] = focus["omitted_queries"].clone();
    } else {
        let mut groups = Vec::new();
        for key in ["owners", "renders"] {
            for owner in data[key]
                .as_array()
                .ok_or(ToolError("query_evidence_unavailable"))?
            {
                if key == "owners"
                    && data["renders"]
                        .as_array()
                        .is_some_and(|rows| rows.contains(owner))
                {
                    continue;
                }
                let repeated = owner["groups"]
                    .as_array()
                    .ok_or(INVALID)?
                    .iter()
                    .filter(|g| g["count"].as_u64().unwrap_or(0) > 1)
                    .collect::<Vec<_>>();
                if !repeated.is_empty() || owner["omitted_groups"] != 0 {
                    groups.push(json!({"event_id":owner["event_id"],"stage":owner["stage"],"groups":repeated,"omitted_groups":owner["omitted_groups"]}));
                }
            }
        }
        result["owners"] = json!(groups);
        result["repeat_metric"] = data["metrics"]["db.repeat"].clone();
        result["omitted_owners"] = data["omitted_owners"].clone();
        result["omitted_renders"] = data["omitted_renders"].clone();
    }
    Ok(result)
}
#[test]
fn summary_does_not_count_missing_timings() {
    use super::test_support::*;
    let f = Fake::default();
    let s = Session::default();
    let policy = Policy::default();
    let c = context(&f, &s, &policy);
    let rows=[Some(4),None,Some(10)].iter().enumerate().map(|(i,x)|json!({"id":i.to_string(),"at":"2026-12-15T00:00:00Z","event":"test","fields":{"duration_us":x}})).collect::<Vec<_>>();
    f.replies
        .lock()
        .unwrap()
        .push_back(Ok(json!({"data":{"records":rows,"next_cursor":null}})));
    let page = aggregate("telemetry_summary", json!({}), &c).unwrap();
    assert_eq!(
        page["groups"][0]["duration_us"],
        json!({"samples":2,"p50":4,"p95":10,"max":10})
    );
    assert_eq!(page["groups"][0]["count"], 3);
}

#[test]
fn repeated_render_is_reported_once() {
    use super::test_support::*;
    let f = Fake::default();
    let s = Session::default();
    let policy = Policy::default();
    let owner =
        json!({"event_id":"ev_a","stage":"render","groups":[{"count":3}],"omitted_groups":0});
    f.replies
        .lock()
        .unwrap()
        .push_back(Ok(json!({"data":{"owners":[owner],"renders":[owner]}})));
    let result = queries(
        "queries_repeated",
        json!({"focus":"ev_a"}),
        &context(&f, &s, &policy),
    )
    .unwrap();
    assert_eq!(result["owners"].as_array().unwrap().len(), 1);
}
