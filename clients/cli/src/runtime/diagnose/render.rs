use serde_json::Value;
use std::fmt::Write;

fn text(v: &Value) -> &str {
    v.as_str().unwrap_or("unknown")
}

fn number(v: &Value) -> String {
    v.as_u64()
        .map_or_else(|| "unknown".into(), |n| n.to_string())
}

fn us(v: &Value) -> String {
    v.as_u64()
        .map_or_else(|| "unknown".into(), |n| format!("{n} us"))
}

fn rows(v: &Value) -> &[Value] {
    v.as_array().map_or(&[], Vec::as_slice)
}

fn names(v: &Value) -> String {
    rows(v).iter().map(text).collect::<Vec<_>>().join(", ")
}

fn omissions(out: &mut String, v: &Value) {
    if let Some(map) = v.as_object() {
        for (key, n) in map {
            if let Some(field) = key.strip_prefix("omitted_")
                && n != 0
            {
                let _ = writeln!(out, "  omitted {field} {n}");
            }
        }
    }
}

pub(super) fn human(envelope: &Value) -> String {
    let d = &envelope["data"];
    let c = &d["coverage"];
    let mut out = format!(
        "diagnose  {}  {}  {}\n{}  {}  {}\n",
        text(&d["runtime_id"]),
        text(&envelope["captured_at"]),
        text(&c["status"]),
        text(&d["observation_id"]),
        text(&d["revision"]),
        text(&d["rules"])
    );
    let _ = writeln!(
        out,
        "Window  {} to {}  examined {}  unattributed queries {}",
        text(&d["window"]["from"]),
        text(&d["window"]["to"]),
        c["examined"],
        c["unattributed_queries"]
    );
    for key in ["enabled", "disabled", "limitations"] {
        if !rows(&c[key]).is_empty() {
            let _ = writeln!(out, "  {key}  {}", names(&c[key]));
        }
    }
    if c["scan_limit"] == true {
        out.push_str("  scan limit reached\n");
    }
    if !c["missing"].is_null() {
        let _ = writeln!(out, "  missing sequences {}", names(&c["missing"]));
    }
    for g in rows(&c["gaps"]) {
        let _ = write!(
            out,
            "  gap {}  affects {}  scope {}  impact {}  count {}",
            text(&g["code"]),
            names(&g["affects"]),
            text(&g["scope"]),
            text(&g["impact"]),
            number(&g["count"])
        );
        if !g["interval_us"].is_null() {
            let _ = write!(out, "  interval {} us", g["interval_us"]);
        }
        out.push('\n');
    }
    for g in rows(&envelope["coverage"]["gaps"]) {
        let _ = writeln!(
            out,
            "  {}  {}  count {}",
            text(&g["section"]),
            text(&g["code"]),
            number(&g["count"])
        );
    }
    omissions(&mut out, c);
    if d["truncated"] == true {
        out.push_str("Report truncated\n");
    }
    omissions(&mut out, d);
    if let Some(index) = d["invocations"].as_array() {
        let _ = writeln!(out, "\nInvocations shown {}", index.len());
        for row in index {
            invocation(&mut out, row);
            let _ = writeln!(
                out,
                "  statements {}  finding IDs shown {}  {}",
                number(&row["statements"]),
                rows(&row["finding_ids"]).len(),
                names(&row["finding_ids"])
            );
        }
    } else {
        focused(&mut out, d);
    }
    out
}

fn invocation(out: &mut String, v: &Value) {
    let _ = write!(
        out,
        "{}  {}  {}",
        text(&v["at"]),
        text(&v["kind"]),
        text(&v["module"])
    );
    if let Some(event) = v["event"].as_str() {
        let _ = write!(out, "  {event}");
    }
    if let Some(connected) = v["connected"].as_bool() {
        let _ = write!(out, "  connected {connected}");
    }
    let _ = writeln!(out, "  {}  {}", text(&v["outcome"]), us(&v["duration_us"]));
    let _ = writeln!(
        out,
        "  {}  {}  {}",
        text(&v["event_id"]),
        text(&v["root_id"]),
        text(&v["span_id"])
    );
    if v["missing_start"] == true {
        out.push_str("  missing start\n");
    }
    if v["late"] == true {
        out.push_str("  late\n");
    }
    if !rows(&v["flags"]).is_empty() {
        let _ = writeln!(out, "  flags {}", names(&v["flags"]));
    }
    if let Some(src) = v.get("source") {
        let _ = writeln!(out, "  definition {}:{}", text(&src["path"]), src["line"]);
    } else if let Some(gap) = v["source_gap"].as_str() {
        let _ = writeln!(out, "  {gap}");
    }
    omissions(out, v);
}

fn database(out: &mut String, db: &Value) {
    if db.is_null() {
        out.push_str("  DB ownership unknown\n");
        return;
    }
    let _ = writeln!(
        out,
        "  observed completions {}  statements {}  controls {}  errors {}  unknown {}  other {}",
        db["completions"],
        db["statements"],
        db["controls"],
        db["errors"],
        db["unknown"],
        db["other"]
    );
    if db["completions"] == 0 {
        return;
    }
    for (key, title) in [
        ("query_us", "execution"),
        ("queue_us", "checkout wait"),
        ("decode_us", "decode"),
        ("total_us", "total"),
    ] {
        let t = &db[key];
        let _ = write!(
            out,
            "    {title:<13} sum {}  max {}  samples {}/{}  missing {}",
            us(&t["sum"]),
            us(&t["max"]),
            t["samples"],
            t["population"],
            t["missing"]
        );
        if let Some(id) = t["max_event_id"].as_str() {
            let _ = write!(out, "  max at {id}");
        }
        out.push('\n');
    }
}

fn breakdown(out: &mut String, v: &Value) {
    database(out, &v["db"]);
    for repo in rows(&v["by_repo"]) {
        let _ = writeln!(out, "  Repo {}", text(&repo["repo"]));
        if rows(&v["by_repo"]).len() > 1
            || v["omitted_by_repo"] != 0
            || repo["completions"] != v["db"]["completions"]
        {
            database(out, repo);
        }
    }
}

fn focused(out: &mut String, d: &Value) {
    out.push_str("\nFocus\n");
    invocation(out, &d["focus"]);
    breakdown(out, &d["focus"]);
    for query in rows(&d["focus"]["queries"]) {
        let site = &query["source"];
        let location = if site.is_object() {
            format!("{}:{}", text(&site["path"]), site["line"])
        } else {
            text(&query["source_gap"]).to_owned()
        };
        let _ = writeln!(
            out,
            "  {}  {} {}  execution {}  wait {}  {}",
            text(&query["event_id"]),
            text(&query["operation"]),
            text(&query["result"]),
            us(&query["query_us"]),
            us(&query["queue_us"]),
            location
        );
    }
    out.push_str("\nRoot metrics\n");
    if let Some(metrics) = d["metrics"].as_object() {
        for (key, m) in metrics {
            let value = if m["unit"] == "us" {
                us(&m["value"])
            } else {
                number(&m["value"])
            };
            let _ = write!(
                out,
                "  {key}  {value}  samples {}/{}",
                m["samples"],
                number(&m["population"])
            );
            for g in rows(&m["gaps"]) {
                let _ = write!(out, "  {} lost {}", text(&g["code"]), number(&g["lost"]));
            }
            out.push('\n');
            omissions(out, m);
        }
    }
    let _ = writeln!(
        out,
        "\nFindings shown {}  suppressed {}",
        rows(&d["findings"]).len(),
        d["suppressed"]
    );
    if let Some(counts) = d["finding_counts"].as_object() {
        for (code, c) in counts {
            if c["complete"] == true {
                let _ = writeln!(out, "  {code}  {}", c["count"]);
            } else {
                let _ = writeln!(out, "  {code}  incomplete ({} observed)", c["count"]);
            }
        }
    }
    for f in rows(&d["findings"]) {
        finding(out, f);
    }
    for key in ["owners", "renders"] {
        if key == "renders" {
            let _ = writeln!(out, "\nRenders  {}", text(&d["render_status"]));
        }
        for v in rows(&d[key]) {
            if key == "owners" && rows(&d["renders"]).contains(v) {
                continue;
            }
            let _ = write!(out, "\n{} owner", text(&v["stage"]));
            if let Some(relation) = v["relation"].as_str() {
                let _ = write!(
                    out,
                    "  relation {relation}  link confidence {}",
                    text(&v["link_confidence"])
                );
            }
            out.push('\n');
            invocation(out, v);
            let focus = &d["focus"];
            if ["span_id", "db", "by_repo", "omitted_by_repo"]
                .iter()
                .all(|k| v[*k] == focus[*k])
            {
                out.push_str("  DB breakdown shown under Focus\n");
            } else {
                breakdown(out, v);
            }
            let _ = writeln!(
                out,
                "  grouped SELECTs {}/{}",
                v["grouped_selects"], v["successful_selects"]
            );
            if v["group_limit"] == true {
                out.push_str("  group limit reached\n");
            }
            for g in rows(&v["groups"]) {
                group(out, g);
            }
        }
    }
    for v in rows(&d["orphaned"]) {
        out.push_str("\nOrphaned span\n");
        invocation(out, v);
    }
    out.push_str("\nUnattributed DB work\n");
    database(out, &d["unattributed"]);
}

fn group(out: &mut String, g: &Value) {
    let _ = writeln!(
        out,
        "  {}  {}  count {}  execution sum {}  samples {}  missing sites {}",
        text(&g["repo"]),
        text(&g["fingerprint"]),
        g["count"],
        us(&g["query_us_sum"]),
        g["samples"],
        g["missing_sites"]
    );
    for site in rows(&g["sites"]) {
        let _ = writeln!(
            out,
            "    callsite {}:{}  count {}",
            text(&site["path"]),
            site["line"],
            site["count"]
        );
    }
    if let Some(h) = g["hypothesis"].as_str() {
        let _ = writeln!(out, "    hypothesis {h}");
    }
    if let Some(code) = g["suppressed"].as_str() {
        let _ = writeln!(out, "    includes {code}  statements {}", g["statements"]);
    }
    let _ = writeln!(out, "  evidence {}", names(&g["evidence"]));
    omissions(out, g);
}

fn finding(out: &mut String, f: &Value) {
    let code = text(&f["code"]);
    let _ = writeln!(
        out,
        "\n{code}  {}  confidence {}  {}  {}",
        text(&f["stage"]),
        text(&f["confidence"]),
        names(&f["reasons"]),
        text(&f["next_action"])
    );
    let _ = writeln!(out, "  {}  owner {}", text(&f["id"]), text(&f["owner"]));
    match code {
        "db.repeat" => return group(out, f),
        "db.pool_wait" => {
            let _ = writeln!(
                out,
                "  {}  {}  checkout wait max {}  sum {}  samples {}",
                text(&f["repo"]),
                text(&f["operation"]),
                us(&f["queue_us_max"]),
                us(&f["queue_us_sum"]),
                f["samples"]
            );
        }
        "db.volume" => {
            let _ = writeln!(out, "  statements {}", f["count"]);
            for g in rows(&f["groups"]) {
                group(out, g);
            }
            omissions(out, f);
        }
        "live.render_repeat" => {
            let _ = writeln!(
                out,
                "  count {}  target {}",
                f["count"],
                names(&f["target"])
            );
        }
        _ => {
            let _ = writeln!(out, "  duration {}", us(&f["duration_us"]));
        }
    }
    let _ = writeln!(out, "  evidence {}", names(&f["evidence"]));
}
