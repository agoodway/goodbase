use super::request::epoch;
use crate::runtime::local::handle;
use chrono::{DateTime, SecondsFormat};
use serde_json::Value;

type Check = fn(&Value) -> bool;
type Fields = &'static [(&'static str, Check)];

fn object(v: &Value, parts: &[Fields]) -> bool {
    v.as_object().is_some_and(|map| {
        map.len() == parts.iter().map(|part| part.len()).sum::<usize>()
            && parts
                .iter()
                .all(|part| part.iter().all(|(k, check)| map.get(*k).is_some_and(check)))
    })
}

fn list(v: &Value, max: usize, check: Check) -> bool {
    v.as_array()
        .is_some_and(|a| a.len() <= max && a.iter().all(check))
}

fn pair(v: &Value, check: Check) -> bool {
    v.is_null()
        || v.as_array()
            .is_some_and(|a| a.len() == 2 && a.iter().all(check))
}

fn one(v: &Value, choices: &str) -> bool {
    v.as_str()
        .is_some_and(|s| choices.split_ascii_whitespace().any(|c| c == s))
}

fn id(v: &Value, prefix: &str) -> bool {
    v.as_str().is_some_and(|s| handle(s, prefix))
}

fn count(v: &Value) -> bool {
    matches!(v.as_u64(), Some(0..=9_007_199_254_740_991))
}

fn positive(v: &Value) -> bool {
    count(v) && v != 0
}

fn nullable_count(v: &Value) -> bool {
    v.is_null() || count(v)
}

fn decimal(v: &Value) -> bool {
    v.as_str().is_some_and(|s| {
        (1..=19).contains(&s.len())
            && (s == "0" || !s.starts_with('0'))
            && s.bytes().all(|b| b.is_ascii_digit())
    })
}

fn label(v: &Value) -> bool {
    v.as_str()
        .is_some_and(|s| (1..=96).contains(&s.len()) && !s.chars().any(char::is_control))
}

fn nullable_label(v: &Value) -> bool {
    v.is_null() || label(v)
}

fn utc(v: &Value) -> bool {
    v.as_str().is_some_and(|s| {
        s.len() == 27
            && DateTime::parse_from_rfc3339(s)
                .is_ok_and(|dt| dt.to_rfc3339_opts(SecondsFormat::Micros, true) == s)
    })
}

const HEADER: Fields = &[
    ("schema", |v| v == "diagnostics.v1"),
    ("rules", |v| v == "local-v1"),
    ("runtime_id", |v| id(v, "ri_")),
    ("epoch", |v| id(v, "ep_")),
    ("observation_id", |v| v.as_str().and_then(epoch).is_some()),
    ("revision", |v| id(v, "rev_")),
    ("build_id", |v| v.is_null() || id(v, "build_")),
    ("watermark", decimal),
    ("window", |v| object(v, &[&[("from", utc), ("to", utc)]])),
    ("coverage", coverage),
    ("truncated", Value::is_boolean),
];

const INDEX: Fields = &[
    ("invocations", |v| {
        list(v, 50, |row| {
            object(
                row,
                &[
                    INVOCATION,
                    &[
                        ("statements", nullable_count),
                        ("finding_ids", |v| list(v, 50, |v| id(v, ""))),
                        ("omitted_finding_ids", count),
                    ],
                ],
            )
        })
    }),
    ("omitted_invocations", count),
];

const FOCUSED: Fields = &[
    ("root_id", |v| id(v, "root_")),
    ("root_event_id", |v| v.is_null() || id(v, "ev_")),
    ("focus", focus),
    ("repos", |v| list(v, 50, label)),
    ("omitted_repos", count),
    ("owners", |v| list(v, 50, owner)),
    ("omitted_owners", count),
    ("renders", |v| list(v, 50, owner)),
    ("omitted_renders", count),
    ("render_status", |v| {
        one(v, "observed unknown none_observed")
    }),
    ("findings", |v| list(v, 50, finding)),
    ("omitted_findings", count),
    ("suppressed", count),
    ("finding_counts", finding_counts),
    ("metrics", metrics),
    ("orphaned", |v| {
        list(v, 50, |row| object(row, &[INVOCATION, SPAN]))
    }),
    ("omitted_orphaned", count),
    ("unattributed", database),
];

fn within_limit(data: &Value, limit: usize) -> bool {
    let fits = |row: &Value, key: &str| {
        row[key]
            .as_array()
            .is_none_or(|values| values.len() <= limit)
    };
    let details = |row: &Value| {
        ["groups", "by_repo", "finding_ids", "queries"]
            .iter()
            .all(|key| fits(row, key))
    };
    fits(&data["coverage"], "gaps")
        && details(&data["focus"])
        && [
            "invocations",
            "findings",
            "renders",
            "owners",
            "orphaned",
            "repos",
        ]
        .iter()
        .all(|key| {
            fits(data, key)
                && data[*key]
                    .as_array()
                    .is_none_or(|rows| rows.iter().all(details))
        })
}

pub(super) fn report(data: &Value, runtime: &str, params: &Value) -> bool {
    let Some(expected) = params["observation_id"].as_str().and_then(epoch) else {
        return false;
    };
    if !within_limit(data, params["limit"].as_u64().unwrap_or(10) as usize)
        || data["runtime_id"] != runtime
        || data["observation_id"] != params["observation_id"]
        || data["epoch"] != format!("ep_{expected}")
        || params
            .get("revision")
            .is_some_and(|rev| data["revision"] != *rev)
    {
        return false;
    }
    match params["focus"].as_str() {
        None => object(data, &[HEADER, INDEX]),
        Some(selected) => {
            object(data, &[HEADER, FOCUSED])
                && (!selected.starts_with("root_") || data["root_id"] == selected)
                && data["root_id"] == data["focus"]["root_id"]
                && if data["focus"]["missing_start"] == true {
                    data["root_event_id"].is_null()
                } else {
                    data["root_event_id"] == data["focus"]["event_id"]
                }
        }
    }
}

const INVOCATION: Fields = &[
    ("root_id", |v| id(v, "root_")),
    ("event_id", |v| id(v, "ev_")),
    ("span_id", |v| id(v, "sp_")),
    ("terminal_id", |v| v.is_null() || id(v, "ev_")),
    ("missing_start", Value::is_boolean),
    ("at", utc),
    ("kind", |v| {
        one(
            v,
            "http.request lv.event lv.component_event lv.mount lv.params lv.render lv.component_update async.work job.perform",
        )
    }),
    ("module", nullable_label),
    ("event", nullable_label),
    ("connected", |v| v.is_null() || v.is_boolean()),
    ("outcome", |v| one(v, "stop exception open")),
    ("duration_us", nullable_count),
];

const SPAN: Fields = &[
    ("emitter_id", |v| id(v, "em_")),
    ("view_id", |v| v.is_null() || id(v, "lv_")),
    ("seq", decimal),
    ("late", Value::is_boolean),
    ("ended_at", |v| v.is_null() || utc(v)),
    ("flags", |v| {
        list(v, 7, |s| {
            one(
                s,
                "redacted label_oversize context_lost enqueue_unknown timing_missing equality_unavailable source_stale",
            )
        })
    }),
];

fn timing(v: &Value) -> bool {
    object(
        v,
        &[&[
            ("sum", nullable_count),
            ("max", nullable_count),
            ("max_event_id", |v| v.is_null() || id(v, "ev_")),
            ("samples", count),
            ("population", count),
            ("missing", count),
        ]],
    )
}

const DB: Fields = &[
    ("completions", count),
    ("controls", count),
    ("statements", count),
    ("errors", count),
    ("unknown", count),
    ("other", count),
    ("query_us", timing),
    ("queue_us", timing),
    ("decode_us", timing),
    ("total_us", timing),
];

fn database(v: &Value) -> bool {
    object(v, &[DB])
}

fn path(v: &Value) -> bool {
    let Some(path) = v.as_str().filter(|s| s.len() <= 256) else {
        return false;
    };
    let Some((app, file)) = path
        .strip_prefix("app/apps/")
        .and_then(|s| s.split_once('/'))
    else {
        return false;
    };
    !app.is_empty()
        && app
            .bytes()
            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'_')
        && file.starts_with("lib/")
        && file.ends_with(".ex")
        && file.split('/').all(|s| {
            !matches!(s, "" | "." | ".." | ".ex")
                && s.bytes()
                    .all(|b| b.is_ascii_alphanumeric() || b"_.-".contains(&b))
        })
}

const LOCATION: Fields = &[("path", path), ("line", positive)];

fn source_gap(v: &Value) -> bool {
    one(v, "source_unavailable source_stale source_limit")
}

fn source(v: &Value) -> Fields {
    if v.get("source").is_some() {
        &[("source", |v| {
            object(v, &[LOCATION, &[("kind", |v| v == "definition")]])
        })]
    } else if v.get("source_gap").is_some() {
        &[("source_gap", source_gap)]
    } else {
        &[]
    }
}

const REPOS: Fields = &[
    ("by_repo", |v| {
        list(v, 50, |row| object(row, &[DB, &[("repo", nullable_label)]]))
    }),
    ("omitted_by_repo", count),
];

fn query(v: &Value) -> bool {
    let location: Fields = if v.get("source").is_some() {
        &[("source", |s| {
            object(s, &[LOCATION, &[("kind", |k| k == "callsite")]])
        })]
    } else {
        &[("source_gap", source_gap)]
    };
    object(
        v,
        &[
            &[
                ("event_id", |v| id(v, "ev_")),
                ("repo", nullable_label),
                ("operation", |v| {
                    v.is_null()
                        || one(
                            v,
                            "SELECT INSERT UPDATE DELETE BEGIN COMMIT ROLLBACK SAVEPOINT RELEASE other",
                        )
                }),
                ("result", |v| one(v, "ok error unknown")),
                ("query_us", nullable_count),
                ("queue_us", nullable_count),
            ],
            location,
        ],
    )
}

fn focus(v: &Value) -> bool {
    let fields: Fields = if v["missing_start"] == true {
        &[("db", Value::is_null)]
    } else {
        &[("db", database)]
    };
    let queries: Fields = if v["missing_start"] == false && v.get("queries").is_some() {
        &[
            ("queries", |v| list(v, 50, query)),
            ("omitted_queries", count),
        ]
    } else {
        &[]
    };
    object(v, &[INVOCATION, SPAN, REPOS, fields, source(v), queries])
}

fn stage(v: &Value) -> bool {
    one(v, "sync async render adjacent")
}

const OWNER: Fields = &[
    ("db", database),
    ("stage", stage),
    ("groups", groups),
    ("omitted_groups", count),
    ("successful_selects", count),
    ("grouped_selects", count),
    ("group_limit", Value::is_boolean),
];

fn owner(v: &Value) -> bool {
    let link: Fields = match v["stage"].as_str() {
        Some("adjacent") => &[
            ("relation", |v| v == "adjacent"),
            ("link_confidence", |v| v == "low"),
        ],
        Some("render") => &[
            ("relation", |v| v == "parent"),
            ("link_confidence", |v| v == "high"),
        ],
        _ => &[],
    };
    object(v, &[INVOCATION, SPAN, REPOS, OWNER, link, source(v)])
}

fn fingerprint(v: &Value) -> bool {
    id(v, "q_")
        || v.as_str()
            .and_then(|s| s.strip_prefix('q'))
            .is_some_and(|s| {
                (1..=4).contains(&s.len())
                    && !s.starts_with('0')
                    && s.bytes().all(|b| b.is_ascii_digit())
            })
}

fn evidence(v: &Value) -> bool {
    list(v, 3, |v| id(v, "ev_"))
}

const GROUP: Fields = &[
    ("fingerprint", fingerprint),
    ("repo", label),
    ("count", count),
    ("query_us_sum", nullable_count),
    ("samples", count),
    ("method", |v| v == "enclosed"),
    ("sites", |v| {
        list(v, 3, |s| {
            object(
                s,
                &[
                    LOCATION,
                    &[("kind", |v| v == "callsite"), ("count", positive)],
                ],
            )
        })
    }),
    ("missing_sites", count),
];

fn omitted_sites(v: &Value) -> Fields {
    if v.get("omitted_sites").is_some() {
        &[("omitted_sites", count)]
    } else {
        &[]
    }
}

fn groups(v: &Value) -> bool {
    list(v, 50, |g| {
        object(g, &[GROUP, &[("evidence", evidence)], omitted_sites(g)])
    })
}

const ACTIONS: [(&str, &str); 6] = [
    ("db.repeat", "inspect_repeated_reads"),
    ("db.volume", "inspect_batching"),
    ("db.pool_wait", "inspect_concurrent_demand"),
    ("live.event_slow", "inspect_callback"),
    ("live.render_slow", "inspect_render"),
    ("live.render_repeat", "inspect_repeated_updates"),
];

fn finding_counts(v: &Value) -> bool {
    v.as_object().is_some_and(|map| map.len() == ACTIONS.len())
        && ACTIONS.iter().all(|(code, _)| {
            object(
                &v[*code],
                &[&[("count", count), ("complete", Value::is_boolean)]],
            )
        })
}

const FINDING: Fields = &[
    ("code", Value::is_string),
    ("next_action", Value::is_string),
    ("id", |v| id(v, "")),
    ("owner", |v| id(v, "sp_")),
    ("stage", stage),
    ("rules", |v| v == "local-v1"),
    ("confidence", |v| one(v, "high medium")),
    ("reasons", |v| {
        list(v, 1, |s| one(s, "measured observed_lower_bound"))
    }),
    ("evidence", evidence),
];

fn finding(v: &Value) -> bool {
    let Some(&(code, _)) = ACTIONS
        .iter()
        .find(|(code, action)| v["code"] == *code && v["next_action"] == *action)
    else {
        return false;
    };
    let details: Fields = match code {
        "db.repeat" => {
            let hypothesis: Fields = if v.get("hypothesis").is_some() {
                &[("hypothesis", |v| v == "possible_loop")]
            } else {
                &[]
            };
            let folded: Fields = if v.get("suppressed").is_some() {
                &[("suppressed", |v| v == "db.volume"), ("statements", count)]
            } else {
                &[]
            };
            return object(v, &[FINDING, GROUP, omitted_sites(v), hypothesis, folded]);
        }
        "db.volume" => &[
            ("count", count),
            ("groups", groups),
            ("omitted_groups", count),
        ],
        "db.pool_wait" => &[
            ("queue_us_max", count),
            ("queue_us_sum", count),
            ("samples", count),
            ("repo", nullable_label),
            ("operation", |v| {
                one(
                    v,
                    "select insert update delete begin commit rollback savepoint release other",
                )
            }),
        ],
        "live.render_repeat" => &[("count", count), ("target", |v| list(v, 3, nullable_label))],
        _ => &[("duration_us", count)],
    };
    object(v, &[FINDING, details])
}

const METRICS: [(&str, &str, &str); 4] = [
    ("db.queries", "count", "sync-completions.v1"),
    ("db.total", "us", "sync-total.v1"),
    ("db.repeat", "count", "local-v1.select-3"),
    ("live_view.handler", "us", "handle-event.v1"),
];

fn metrics(v: &Value) -> bool {
    v.as_object().is_some_and(|map| map.len() == METRICS.len())
        && METRICS.iter().all(|&(key, unit, semantics)| {
            let m = &v[key];
            m["unit"] == unit && m["semantics"] == semantics && fact(m)
        })
}

fn references(v: &Value) -> bool {
    let Some(rows) = v.as_array().filter(|rows| rows.len() <= 2) else {
        return false;
    };
    let mut last = None;
    for row in rows {
        let prefix = match row["kind"].as_str() {
            Some("event") => "ev_",
            Some("finding") => "",
            _ => return false,
        };
        if !row.as_object().is_some_and(|map| map.len() == 2) || !id(&row["id"], prefix) {
            return false;
        }
        let key = (row["kind"].as_str(), row["id"].as_str());
        if last.is_some_and(|previous| previous >= key) {
            return false;
        }
        last = Some(key);
    }
    true
}

fn fact_gap(v: &Value) -> bool {
    object(
        v,
        &[&[
            ("lost", nullable_count),
            ("code", |v| {
                one(v,"unknown_coverage dropped sampled evicted truncated untracked_child capture_disabled
            redacted_selector stale_revision missing_duration equality_denied detector_disabled
            scan_limit unsupported_metric missing_start missing_stop exceptional_root
            trace_active trace_unknown missing_trial expired unpinned_revision active aborted
            timed_out no_unique_root ambiguous_attribution")
            }),
        ]],
    )
}

fn fact(v: &Value) -> bool {
    if !object(
        v,
        &[&[
            ("unit", Value::is_string),
            ("semantics", Value::is_string),
            ("value", nullable_count),
            ("samples", count),
            ("population", nullable_count),
            ("omitted_refs", count),
            ("gaps", |v| {
                v.as_array().is_some_and(|rows| rows.iter().all(fact_gap))
            }),
            ("refs", references),
        ]],
    ) {
        return false;
    }
    if v["gaps"].as_array().is_some_and(Vec::is_empty) {
        count(&v["value"]) && v["population"] == v["samples"]
    } else {
        v["value"].is_null()
            && v["population"]
                .as_u64()
                .is_none_or(|n| v["samples"].as_u64() <= Some(n))
    }
}

fn family(v: &Value) -> bool {
    one(v, "lv http domain job async render db equality")
}

fn gap(v: &Value) -> bool {
    let code = &v["code"];
    if source_gap(code) && v["affects"][0] != "source" {
        return false;
    }
    object(
        v,
        &[&[
            ("code", |v| {
                source_gap(v) || one(v,"ingress_busy oversize projection context_lost mapping_lost handler_down pending_ingress
            root_start_missing open_span parent_missing reconciliation_incomplete enqueue_unknown source_disabled
            prehistory_unknown scan_limit evicted ambiguous_attribution unknown_coverage dropped untracked_child
            capture_disabled missing_duration equality_denied unsupported_metric missing_start missing_stop
            exceptional_root trace_active trace_unknown interaction_link_missing")
            }),
            ("scope", |v| one(v, "node cut root")),
            ("count", nullable_count),
            ("impact", |v| one(v, "known unknown possible")),
            ("interval_us", |v| pair(v, count)),
            ("affects", |v| {
                list(v, 1, |s| {
                    family(s)
                        || METRICS.iter().any(|&(key, _, _)| s == key)
                        || one(s, "all invocations render_attribution source")
                })
            }),
        ]],
    )
}

fn coverage(v: &Value) -> bool {
    object(
        v,
        &[&[
            ("status", |v| one(v, "complete partial unavailable")),
            ("examined", count),
            ("scan_limit", Value::is_boolean),
            ("unattributed_queries", count),
            ("enabled", |v| list(v, 8, family)),
            ("disabled", |v| list(v, 8, family)),
            ("limitations", |v| {
                list(v, 8, |s| {
                    one(
                        s,
                        "matched_dispatch_only callback_only registered_domain_only wrapped_jobs_only finite_horizon in_flight_producers",
                    )
                })
            }),
            ("missing", |v| pair(v, decimal)),
            ("gaps", |v| list(v, 50, gap)),
            ("omitted_gaps", count),
        ]],
    )
}
