use super::{Failure, is_production};
use std::collections::HashSet;

#[derive(Default)]
pub(super) struct Arguments<'a> {
    pub id: Option<&'a str>,
    pub flags: Vec<(&'a str, &'a str)>,
    pub worktree: Option<&'a str>,
    pub instance: Option<&'a str>,
    pub timeout_ms: u64,
}

fn domain_flag(op: &str, flag: &str) -> bool {
    matches!(
        (op, flag),
        ("supervision", "--root" | "--depth" | "--limit")
            | ("processes", "--sort" | "--limit")
            | (
                "diagnose",
                "--observation" | "--focus" | "--snapshot" | "--limit"
            )
            | (
                "observe.start",
                "--tab" | "--event" | "--view" | "--key" | "--ttl-ms" | "--grace-ms"
            )
            | ("observe.recent", "--since-ms")
            | (
                "observe.recent" | "observe.events",
                "--root" | "--kind" | "--snapshot" | "--cursor" | "--limit"
            )
            | (
                "trace.plan" | "trace.start",
                "--module"
                    | "--mfa"
                    | "--observation"
                    | "--process"
                    | "--view"
                    | "--duration-ms"
                    | "--max-events"
            )
            | ("trace.start", "--request-id")
            | ("trace.read", "--limit" | "--cursor")
            | (
                "investigate",
                "--workload" | "--patch" | "--policy" | "--out"
            )
            | ("verify.freeze", "--manifest" | "--out")
            | ("verify.assert", "--run" | "--policy")
            | ("verify.compare", "--baseline" | "--candidate" | "--policy")
            | ("observations" | "observation", "--node")
            | ("observations" | "incidents", "--action" | "--cursor")
            | ("incidents", "--occurrence")
            | ("nodes" | "observations" | "incidents", "--limit")
            | (
                "operation-examples",
                "--operation"
                    | "--revision"
                    | "--outcome"
                    | "--build"
                    | "--from"
                    | "--to"
                    | "--limit"
                    | "--cursor"
            )
    ) || (is_production(op) && matches!(flag, "--env" | "--account" | "--deployment" | "--reason"))
}

fn separate_value(flag: &str, value: &str) -> bool {
    if !value.starts_with("--") {
        return true;
    }
    matches!(
        flag,
        "--tab" | "--cursor" | "--snapshot" | "--key" | "--request-id"
    ) && !super::OPERATIONS
        .iter()
        .any(|(op, _)| domain_flag(op, value))
        && !matches!(
            value,
            "--" | "--window"
                | "--production"
                | "--json"
                | "--target"
                | "--worktree"
                | "--instance"
                | "--timeout-ms"
                | "--url"
                | "--account"
                | "--api-key"
                | "--config"
                | "--timeout"
                | "--header"
                | "--body"
                | "--query"
        )
}

impl<'a> Arguments<'a> {
    pub fn parse(op: &str, argv: &'a [String]) -> Result<Self, Failure> {
        let production = is_production(op);
        let local = !production && !matches!(op, "verify.assert" | "verify.compare");
        let mut parsed = Self {
            timeout_ms: if op == "verify.freeze" { 5000 } else { 2000 },
            ..Self::default()
        };
        let mut args = argv.iter().map(String::as_str).peekable();
        if matches!(
            op,
            "process"
                | "component"
                | "observe.get"
                | "observe.stop"
                | "observe.events"
                | "trace.read"
                | "trace.stop"
                | "trace.status"
        ) {
            parsed.id = args.next_if(|s| !s.starts_with('-'));
        }
        let mut seen = HashSet::new();
        while let Some(arg) = args.next() {
            if matches!(op, "incident" | "observation")
                && !arg.starts_with('-')
                && parsed.id.is_none()
            {
                parsed.id = Some(arg);
                continue;
            }
            let (flag, inline) = arg
                .split_once('=')
                .map_or((arg, None), |(k, v)| (k, Some(v)));
            if !seen.insert(flag) && !matches!(flag, "--mfa" | "--module") {
                return Err(Failure::Invalid);
            }
            let mut value = || {
                inline
                    .or_else(|| args.next().filter(|s| separate_value(flag, s)))
                    .filter(|s| !s.is_empty())
                    .ok_or(Failure::Invalid)
            };
            match flag {
                "--json" if inline.is_none() => (),
                "--production" if production && inline.is_none() => (),
                "--applied" if op == "investigate" && inline.is_none() => {
                    parsed.flags.push((flag, ""))
                }
                "--window" if op == "observe.start" && inline.is_none() => {
                    parsed.flags.push((flag, ""))
                }
                "--target" if local && value()? == "local" => (),
                "--worktree" if local => {
                    let path = value()?;
                    if path.starts_with('-') {
                        return Err(Failure::Invalid);
                    }
                    parsed.worktree = Some(path);
                }
                "--instance" if local && op != "investigate" => {
                    let id = value()?;
                    if !super::handle(id, "ri_") {
                        return Err(Failure::Invalid);
                    }
                    parsed.instance = Some(id);
                }
                "--timeout-ms" if local && op != "investigate" => {
                    let ms = value()?;
                    if !ms.bytes().all(|b| b.is_ascii_digit()) {
                        return Err(Failure::Invalid);
                    }
                    parsed.timeout_ms = ms
                        .parse()
                        .ok()
                        .filter(|n| (100..=5000).contains(n))
                        .ok_or(Failure::Invalid)?;
                }
                _ if domain_flag(op, flag) => parsed.flags.push((flag, value()?)),
                _ => return Err(Failure::Invalid),
            }
        }
        // Operation examples exist only in production, so the flag is optional there.
        if production && op != "operation-examples" && !seen.contains("--production") {
            return Err(Failure::Invalid);
        }
        Ok(parsed)
    }
}
