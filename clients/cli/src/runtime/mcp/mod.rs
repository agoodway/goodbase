mod active;
mod analysis;
mod contracts;
mod cursor;
mod history;
mod inspection;
mod search;
mod server;
#[cfg(test)]
mod test_support;

use super::{Failure, OPERATIONS, local};
use contracts::*;
use serde_json::Value;
use std::time::Instant;

pub(super) const HISTORY: [&str; 4] = [
    "history.status",
    "history.page",
    "history.get",
    "history.context",
];

impl From<Failure> for ToolError {
    fn from(f: Failure) -> Self {
        match f {
            Failure::Local(code, _) => Self(code.fields().0),
            Failure::Invalid => Self("invalid_request"),
            _ => Self("unavailable"),
        }
    }
}

// Only typed tool fields become flags. Never accept output paths or CLI switches.
fn invoke(
    worktree: &str,
    instance: &str,
    op: &str,
    mut params: Value,
    deadline: Instant,
    validate: impl FnOnce(&mut Value) -> bool,
) -> ToolResult {
    let ms = deadline
        .saturating_duration_since(Instant::now())
        .as_millis()
        .min(1000);
    if ms < 100 {
        return Err(ToolError("timeout"));
    }
    let mut args = vec![
        format!("--worktree={worktree}"),
        format!("--timeout-ms={ms}"),
        "--json".into(),
    ];
    if !instance.is_empty() {
        args.push(format!("--instance={instance}"))
    } else if op != "discover" {
        return Err(INVALID);
    }
    let reply = if HISTORY.contains(&op) {
        let parsed = super::Arguments::parse("overview", &args)?;
        local::Options::new(&parsed)
            .with_deadline(deadline)
            .pin()?
            .call(op, params)?
            .into_reply(validate)?
    } else {
        let handler = OPERATIONS
            .iter()
            .find_map(|(name, h)| (*name == op).then_some(*h).flatten())
            .filter(|_| {
                matches!(
                    op,
                    "discover"
                        | "overview"
                        | "health"
                        | "supervision"
                        | "processes"
                        | "process"
                        | "components"
                        | "component"
                        | "diagnose"
                ) || op.starts_with("observe.")
                    || op.starts_with("trace.")
            })
            .ok_or(INVALID)?;
        let map = params.as_object_mut().ok_or(INVALID)?;
        if let Some(id) = map.remove("id") {
            let id = id.as_str().ok_or(INVALID)?;
            if id.starts_with('-') {
                return Err(INVALID);
            }
            args.insert(0, id.into());
        }
        for (k, v) in map {
            if !matches!(
                k.as_str(),
                "limit"
                    | "sort"
                    | "root"
                    | "depth"
                    | "observation"
                    | "focus"
                    | "snapshot"
                    | "tab"
                    | "event"
                    | "view"
                    | "key"
                    | "ttl_ms"
                    | "grace_ms"
                    | "since_ms"
                    | "kind"
                    | "cursor"
                    | "module"
                    | "mfa"
                    | "process"
                    | "duration_ms"
                    | "max_events"
                    | "request_id"
                    | "window"
            ) {
                return Err(INVALID);
            }
            if k == "window" && v == true {
                args.push("--window".into());
                continue;
            }
            for item in v
                .as_array()
                .map(Vec::as_slice)
                .unwrap_or_else(|| std::slice::from_ref(v))
            {
                let value = match item {
                    Value::String(s) => s.clone(),
                    Value::Number(n) => n.to_string(),
                    _ => return Err(INVALID),
                };
                args.push(format!("--{}={value}", k.replace('_', "-")));
            }
        }
        handler(op, &args)?
    };
    if reply.envelope["ok"] != true {
        let code = reply.envelope["error"]["code"]
            .as_str()
            .and_then(local::Code::parse)
            .ok_or(ToolError("protocol_error"))?;
        return Err(ToolError(code.fields().0));
    }
    Ok(reply.envelope)
}

fn tools(policy: &Policy) -> Vec<Tool> {
    let mut tools = inspection::tools();
    tools.extend(search::tools());
    tools.extend(active::tools(policy));
    tools.extend(analysis::tools());
    tools
}

fn parse(args: &[String]) -> Result<Policy, ToolError> {
    let mut policy = Policy::default();
    let mut args = args.iter();
    let mut path = None;
    while let Some(arg) = args.next() {
        match arg.as_str() {
            "--allow-observe" if !policy.observe => policy.observe = true,
            "--allow-trace" if !policy.trace => policy.trace = true,
            "--instance" if policy.instance.is_none() => {
                policy.instance = Some(
                    args.next()
                        .filter(|v| super::handle(v, "ri_"))
                        .ok_or(INVALID)?
                        .clone(),
                )
            }
            "--worktree" if path.is_none() => {
                path = Some(std::path::Path::new(args.next().ok_or(INVALID)?))
            }
            _ => return Err(INVALID),
        }
    }
    if policy.trace && !policy.observe {
        return Err(INVALID);
    }
    policy.worktree = local::umbrella(path)?
        .parent()
        .and_then(std::path::Path::to_str)
        .ok_or(INVALID)?
        .to_string();
    Ok(policy)
}

pub(super) fn run(args: &[String]) -> crate::Exit {
    match parse(args).and_then(server::run) {
        Ok(()) => crate::Exit::Success,
        Err(e) => {
            eprintln!("Runtime MCP: {}", e.0);
            if e == INVALID {
                crate::Exit::Invalid
            } else {
                crate::Exit::Failure
            }
        }
    }
}
