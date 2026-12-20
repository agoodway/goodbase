#[cfg(not(all(target_os = "linux", feature = "runtime-local")))]
pub(super) const HANDLER: Option<super::Handler> = None;

#[cfg(all(target_os = "linux", feature = "runtime-local"))]
pub(super) const HANDLER: Option<super::Handler> = Some(linux::run);

#[cfg(all(target_os = "linux", feature = "runtime-local"))]
mod linux {
    use crate::runtime::{
        Arguments, Failure, Reply,
        local::{self, Options, fields, timestamp},
    };
    use serde_json::{Value, json};

    pub(super) fn run(op: &str, args: &[String]) -> Result<Reply, Failure> {
        let parsed = Arguments::parse(op, args)?;
        let options = Options::new(&parsed);
        let params = parse(op, &parsed)?;
        if op == "discover" {
            return options.discover();
        }
        let session = options.pin()?;
        let response = session.call(op, params.clone())?;
        let build_gap = response.envelope()["coverage"]["gaps"]
            .as_array()
            .is_some_and(|rows| {
                rows.iter()
                    .any(|gap| gap["section"] == "build_id" && gap["code"] == "unavailable")
            });
        response.into_reply(|data| {
            (op != "overview" || build_gap == data["build_id"].is_null())
                && project(op, &params, data)
        })
    }

    fn parse(op: &str, args: &Arguments) -> Result<Value, Failure> {
        let mut params = json!({});
        if matches!(op, "component" | "process") {
            let id = args.id.ok_or(Failure::Invalid)?;
            if (op == "component" && component_id(id))
                || (op == "process" && local::handle(id, "pr_"))
            {
                return Ok(json!({"id":id}));
            }
            return Err(Failure::Invalid);
        }
        for &(flag, value) in &args.flags {
            let key = flag.strip_prefix("--").ok_or(Failure::Invalid)?;
            params[key] = match (op, key, value) {
                ("supervision", "root", "core" | "web" | "all")
                | ("processes", "sort", "queue" | "memory" | "reductions") => json!(value),
                ("supervision", "depth", _) | ("processes" | "supervision", "limit", _)
                    if value.bytes().all(|b| b.is_ascii_digit()) =>
                {
                    let range = if key == "depth" { 0..=2 } else { 1..=100 };
                    json!(
                        value
                            .parse::<u8>()
                            .ok()
                            .filter(|n| range.contains(n))
                            .ok_or(Failure::Invalid)?
                    )
                }
                _ => return Err(Failure::Invalid),
            };
        }
        Ok(params)
    }

    fn name(s: &str, limit: usize) -> bool {
        s.len() <= limit
            && s.starts_with(|c: char| c.is_ascii_lowercase())
            && s.bytes()
                .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'_')
    }
    fn component_id(s: &str) -> bool {
        s.split_once('.')
            .is_some_and(|(ns, key)| name(ns, 31) && name(key, 31))
    }
    fn process_id(v: &Value) -> bool {
        v.is_null() || v.as_str().is_some_and(|s| local::handle(s, "pr_"))
    }
    fn refs(row: &Value) -> bool {
        process_id(&row["process_id"])
            && (row["component_id"].is_null()
                || row["component_id"].as_str().is_some_and(component_id))
    }
    fn process(row: &mut Value) -> bool {
        fields(
            row,
            &[
                "process_id",
                "component_id",
                "status",
                "message_queue_len",
                "memory_bytes",
                "reductions",
            ],
        ) && refs(row)
            && matches!(
                row["status"].as_str(),
                Some(
                    "running"
                        | "runnable"
                        | "waiting"
                        | "suspended"
                        | "garbage_collecting"
                        | "exiting"
                        | "unknown"
                )
            )
            && ["message_queue_len", "memory_bytes", "reductions"]
                .iter()
                .all(|k| row[k].is_u64())
    }

    fn node(row: &mut Value) -> bool {
        fields(
            row,
            &[
                "index",
                "parent_index",
                "root",
                "kind",
                "state",
                "component_id",
                "process_id",
            ],
        ) && refs(row)
            && row["index"].is_u64()
            && (row["parent_index"].is_null() || row["parent_index"].is_u64())
            && matches!(row["root"].as_str(), Some("core" | "web"))
            && matches!(row["kind"].as_str(), Some("supervisor" | "worker"))
            && matches!(
                row["state"].as_str(),
                Some("running" | "restarting" | "undefined" | "gone" | "unknown")
            )
    }

    const CHECKS: [&str; 5] = [
        "core.supervisor",
        "web.supervisor",
        "core.repo",
        "web.endpoint",
        "core.settings_cache",
    ];
    fn check(row: &mut Value) -> bool {
        fields(row, &["id", "status", "process_id"])
            && row["id"].as_str().is_some_and(|id| CHECKS.contains(&id))
            && matches!(row["status"].as_str(), Some("pass" | "fail" | "unknown"))
            && process_id(&row["process_id"])
    }

    fn metrics(value: &Value, descriptor: bool) -> bool {
        value.as_object().is_some_and(|map| {
            map.len() <= 12
                && map.iter().all(|(key, v)| {
                    name(key, 31)
                        && if descriptor {
                            matches!(
                                v.as_str(),
                                Some("count" | "bytes" | "milliseconds" | "boolean")
                            )
                        } else {
                            v.is_boolean() || v.is_u64()
                        }
                })
        })
    }

    fn component(data: &mut Value, id: &Value) -> bool {
        if !fields(data, &["id", "status", "process_id", "metrics"])
            || data["id"] != *id
            || !matches!(
                data["status"].as_str(),
                Some("running" | "stopped" | "disabled" | "unknown")
            )
            || !process_id(&data["process_id"])
            || (data["status"] == "stopped" && !data["process_id"].is_null())
            || !metrics(&data["metrics"], false)
        {
            return false;
        }
        let Some(map) = data["metrics"].as_object() else {
            return false;
        };
        match id.as_str() {
            Some("core.settings_cache") => {
                (data["status"] != "running" || map.len() == 2)
                    && map.iter().all(|(k, v)| {
                        matches!(k.as_str(), "entry_count" | "memory_bytes") && v.is_u64()
                    })
            }
            Some(id) if CHECKS.contains(&id) || id == "core.debug_log" => map.is_empty(),
            _ => true,
        }
    }

    fn collection(
        data: &mut Value,
        key: &str,
        cap: usize,
        validate: fn(&mut Value) -> bool,
    ) -> bool {
        let Some(count) = data["returned"].as_u64() else {
            return false;
        };
        (data["total"].is_null() || data["total"].as_u64().is_some_and(|total| total >= count))
            && data[key].as_array_mut().is_some_and(|rows| {
                rows.len() <= cap && rows.len() as u64 == count && rows.iter_mut().all(validate)
            })
    }

    fn advertised(data: &Value) -> bool {
        let (Some(caps), Some(ops)) = (
            data["capabilities"].as_array(),
            data["operations"].as_array(),
        ) else {
            return false;
        };
        let mut expected = Vec::new();
        let mut previous = "";
        for cap in caps {
            let Some(id) = cap["id"].as_str() else {
                return false;
            };
            if previous >= id
                || cap
                    != &json!({"id":id,"enabled":true,"reason":null,"max_bytes":65536,"max_ms":1000})
            {
                return false;
            }
            previous = id;
            match id {
                "inspection.v1" => expected.extend([
                    "overview",
                    "health",
                    "supervision",
                    "processes",
                    "process",
                    "components",
                    "component",
                ]),
                "observation.v1" => expected.extend([
                    "observe.status",
                    "observe.start",
                    "observe.get",
                    "observe.stop",
                    "observe.events",
                    "observe.recent",
                ]),
                "history.v1" => expected.extend(crate::runtime::mcp::HISTORY),
                "diagnostics.v1" => expected.push("diagnose"),
                "verification.v1" => expected.push("verify.sample"),
                "trace.v1" => expected.extend([
                    "trace.plan",
                    "trace.start",
                    "trace.status",
                    "trace.stop",
                    "trace.read",
                ]),
                _ => return false,
            }
        }
        expected.contains(&"overview")
            && ops.len() == expected.len()
            && expected.iter().all(|name| ops.iter().any(|op| op == name))
    }

    fn overview(data: &mut Value) -> bool {
        fields(
            data,
            &[
                "started_at",
                "environment",
                "build_id",
                "uptime_ms",
                "elixir_version",
                "otp_release",
                "schedulers_online",
                "process_count",
                "process_limit",
                "run_queue",
                "apps",
                "returned",
                "total",
                "operations",
                "roots",
                "component_count",
                "capabilities",
            ],
        ) && timestamp(&data["started_at"])
            && data["environment"] == "dev"
            && (data["build_id"].is_null()
                || data["build_id"]
                    .as_str()
                    .is_some_and(|s| local::handle(s, "build_")))
            && [
                "uptime_ms",
                "schedulers_online",
                "process_count",
                "process_limit",
                "run_queue",
            ]
            .iter()
            .all(|k| data[k].is_u64())
            && ["elixir_version", "otp_release"].iter().all(|k| {
                data[k].as_str().is_some_and(|s| {
                    s.len() <= 96
                        && s.starts_with(|c: char| c.is_ascii_digit())
                        && s.bytes()
                            .all(|b| b.is_ascii_alphanumeric() || b".+_-".contains(&b))
                })
            })
            && data["component_count"].as_u64().is_some_and(|n| n <= 64)
            && advertised(data)
            && data["roots"].as_array().is_some_and(|roots| {
                roots.len() <= 2 && roots.iter().all(|r| r == "core" || r == "web")
            })
            && collection(data, "apps", 64, |row| {
                fields(row, &["id", "started"])
                    && row["id"].as_str().is_some_and(|s| name(s, 96))
                    && row["started"].is_boolean()
            })
    }

    fn project(op: &str, params: &Value, data: &mut Value) -> bool {
        let limit = |default| params["limit"].as_u64().unwrap_or(default) as usize;
        match op {
            "overview" => overview(data),
            "health" => {
                fields(data, &["status", "checks", "returned", "total"])
                    && matches!(data["status"].as_str(), Some("ok" | "degraded" | "unknown"))
                    && collection(data, "checks", 5, check)
            }
            "supervision" => {
                fields(data, &["nodes", "returned", "total"])
                    && collection(data, "nodes", limit(50), node)
            }
            "processes" => {
                fields(
                    data,
                    &[
                        "processes",
                        "returned",
                        "total",
                        "examined",
                        "population_at_start",
                    ],
                ) && data["examined"].as_u64().is_some_and(|n| n <= 512)
                    && data["population_at_start"]
                        .as_u64()
                        .is_some_and(|n| n <= 10000)
                    && collection(data, "processes", limit(20), process)
            }
            "process" => {
                fields(data, &["process"])
                    && process(&mut data["process"])
                    && data["process"]["process_id"] == params["id"]
            }
            "component" => component(data, &params["id"]),
            "components" => {
                fields(data, &["components", "returned", "total"])
                    && collection(data, "components", 64, |row| {
                        fields(row, &["id", "metrics"])
                            && row["id"].as_str().is_some_and(component_id)
                            && metrics(&row["metrics"], true)
                    })
            }
            _ => false,
        }
    }
}
