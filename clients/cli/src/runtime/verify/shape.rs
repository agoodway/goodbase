use serde_json::Value;

pub(super) fn keys(value: &Value, names: &str) -> bool {
    value.as_object().is_some_and(|map| {
        map.len() == names.split_ascii_whitespace().count()
            && names
                .split_ascii_whitespace()
                .all(|key| map.contains_key(key))
    })
}

pub(super) fn rows(value: &Value, names: &str) -> bool {
    value
        .as_array()
        .is_some_and(|rows| rows.iter().all(|row| keys(row, names)))
}

pub(super) fn digest(value: &Value, prefix: &str) -> bool {
    value
        .as_str()
        .and_then(|s| s.strip_prefix(prefix))
        .is_some_and(|s| {
            s.len() == 64
                && s.bytes()
                    .all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase())
        })
}

pub(super) fn timestamp(value: &Value) -> bool {
    value.as_str().is_some_and(|s| {
        s.len() == 27
            && chrono::DateTime::parse_from_rfc3339(s)
                .is_ok_and(|dt| dt.to_rfc3339_opts(chrono::SecondsFormat::Micros, true) == s)
    })
}

fn verdict(value: &Value) -> bool {
    matches!(value.as_str(), Some("pass" | "fail" | "inconclusive"))
}

fn side(value: &Value) -> bool {
    keys(value, "run_id runtime_id build_id observations")
        && digest(&value["run_id"], "run_")
        && value["observations"]
            .as_array()
            .is_some_and(|items| (1..=10).contains(&items.len()))
}

fn check(row: &Value) -> bool {
    const FIELDS: &str = "id metric reduce test limit unit status reasons baseline_values \
        candidate_values baseline candidate delta change_bp refs omitted_refs";
    keys(row, FIELDS)
        && verdict(&row["status"])
        && rows(&row["refs"], "side trial kind id")
        && row["omitted_refs"].is_u64()
}

pub(super) fn report(data: &Value, mode: &str) -> bool {
    const FIELDS: &str = "schema evaluator mode report_id policy_id evaluated_at status exit_code \
        workload gate baseline candidate checks gaps omitted_gaps";
    let gate = &data["gate"];
    let baseline = if mode == "compare" {
        side(&data["baseline"]) && verdict(&gate["baseline"])
    } else {
        data["baseline"].is_null() && gate["baseline"].is_null()
    };
    keys(data, FIELDS)
        && data["schema"] == "gb.runtime.report.v1"
        && data["mode"] == mode
        && data["evaluator"] == "1"
        && digest(&data["report_id"], "report_")
        && digest(&data["policy_id"], "policy_")
        && timestamp(&data["evaluated_at"])
        && verdict(&data["status"])
        && keys(gate, "baseline candidate reasons")
        && rows(&gate["reasons"], "side trial code")
        && side(&data["candidate"])
        && verdict(&gate["candidate"])
        && baseline
        && rows(&data["gaps"], "side trial code affects lost")
        && data["omitted_gaps"].is_u64()
        && data["checks"]
            .as_array()
            .is_some_and(|checks| (1..=16).contains(&checks.len()) && checks.iter().all(check))
}
