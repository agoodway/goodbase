mod arguments;
mod diagnose;
mod inspection;
#[cfg(all(target_os = "linux", feature = "runtime-local"))]
mod investigate;
#[cfg(all(target_os = "linux", feature = "runtime-local"))]
mod local;
#[cfg(all(target_os = "linux", feature = "runtime-local"))]
mod mcp;
mod observe;
mod production;
mod trace;
mod verify;

use crate::{Exit, commands::base::RUNTIME, output};
use arguments::Arguments;
use chrono::{DateTime, SecondsFormat, Utc};
use serde_json::{Value, json};
use std::time::{Instant, SystemTime};

type Handler = fn(&str, &[String]) -> Result<Reply, Failure>;

#[derive(Debug, PartialEq, Eq)]
enum Failure {
    Invalid,
    Disabled,
    Internal,
    #[cfg(all(target_os = "linux", feature = "runtime-local"))]
    Local(local::Code, Option<String>),
}

struct Reply {
    envelope: Value,
    human: String,
}

const OPERATIONS: &[(&str, Option<Handler>)] = &[
    ("discover", inspection::HANDLER),
    ("overview", inspection::HANDLER),
    ("health", inspection::HANDLER),
    ("supervision", inspection::HANDLER),
    ("processes", inspection::HANDLER),
    ("process", inspection::HANDLER),
    ("components", inspection::HANDLER),
    ("component", inspection::HANDLER),
    ("observe.status", observe::HANDLER),
    ("observe.start", observe::HANDLER),
    ("observe.stop", observe::HANDLER),
    ("observe.get", observe::HANDLER),
    ("observe.events", observe::HANDLER),
    ("observe.recent", observe::HANDLER),
    ("diagnose", diagnose::HANDLER),
    #[cfg(all(target_os = "linux", feature = "runtime-local"))]
    ("investigate", Some(investigate::run)),
    #[cfg(not(all(target_os = "linux", feature = "runtime-local")))]
    ("investigate", None),
    ("trace.plan", trace::HANDLER),
    ("trace.start", trace::HANDLER),
    ("trace.status", trace::HANDLER),
    ("trace.stop", trace::HANDLER),
    ("trace.read", trace::HANDLER),
    ("verify.freeze", verify::HANDLER),
    ("verify.assert", verify::HANDLER),
    ("verify.compare", verify::HANDLER),
    ("nodes", production::HANDLER),
    ("observations", production::HANDLER),
    ("observation", production::HANDLER),
    ("incidents", production::HANDLER),
    ("incident", production::HANDLER),
];

fn select(argv: &[String]) -> Option<(&'static str, Option<Handler>, &[String])> {
    let (verb, rest) = match argv.split_first() {
        Some((verb, rest)) if !verb.starts_with('-') => (verb.as_str(), rest),
        _ => (RUNTIME.default, argv),
    };
    OPERATIONS.iter().find_map(|&(operation, handler)| {
        let args = match operation.split_once('.') {
            Some((group, sub)) if group == verb && rest.first()? == sub => &rest[1..],
            None if operation == verb => rest,
            _ => return None,
        };
        Some((operation, handler, args))
    })
}

fn is_production(operation: &str) -> bool {
    matches!(
        operation,
        "nodes" | "observations" | "observation" | "incidents" | "incident"
    )
}

fn handle(value: &str, prefix: &str) -> bool {
    value.strip_prefix(prefix).is_some_and(|hex| {
        hex.len() == 32
            && hex
                .bytes()
                .all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase())
    })
}

fn failure(
    operation: &str,
    verify: bool,
    failure: Failure,
    started: Instant,
    captured: SystemTime,
) -> (Reply, Exit) {
    if is_production(operation) {
        let code = if failure == Failure::Invalid {
            "invalid_request"
        } else {
            "protocol_error"
        };
        return (production::error(operation, code, started), Exit::Failure);
    }
    let (code, message) = match failure {
        #[cfg(all(target_os = "linux", feature = "runtime-local"))]
        Failure::Local(code, _) => code.fields(),
        Failure::Invalid => ("invalid_request", "Invalid Runtime command or options."),
        Failure::Internal => ("internal", "Invalid Runtime result."),
        Failure::Disabled if !cfg!(target_os = "linux") && !verify && !is_production(operation) => {
            (
                "unsupported_platform",
                "Local Runtime access requires Linux.",
            )
        }
        Failure::Disabled => (
            "disabled",
            "This Runtime operation is unavailable in this build.",
        ),
    };
    let mut envelope = json!({
        "version": 1, "operation": operation, "ok": false,
        "worktree_id": null, "runtime_id": null,
        "captured_at": DateTime::<Utc>::from(captured).to_rfc3339_opts(SecondsFormat::Millis, true),
        "duration_ms": started.elapsed().as_millis(),
        "coverage": {
            "scope": if matches!(operation, "verify.assert" | "verify.compare") { "offline" } else { "worktree" },
            "complete": false, "truncated": false, "gaps": []
        },
        "redaction": "summary_v1", "data": null,
        "error": {"code": code, "retryable": false, "message": message}
    });
    #[cfg(all(target_os = "linux", feature = "runtime-local"))]
    if let Failure::Local(code, ref tree) = failure {
        envelope["worktree_id"] = json!(tree);
        envelope["error"]["retryable"] = json!(code.retryable());
    }
    let exit = if verify {
        let (status, exit) = match failure {
            Failure::Invalid => ("invalid", Exit::Invalid),
            _ => ("error", Exit::Operational),
        };
        envelope["status"] = json!(status);
        envelope["exit_code"] = json!(exit as i32);
        envelope["error"]["field"] = Value::Null;
        exit
    } else {
        Exit::Failure
    };
    (
        Reply {
            envelope,
            human: message.into(),
        },
        exit,
    )
}

fn outcome(envelope: &Value, verify: bool) -> Result<Exit, Failure> {
    let ok = envelope["ok"].as_bool().ok_or(Failure::Internal)?;
    if !verify {
        return Ok(if ok { Exit::Success } else { Exit::Failure });
    }
    let result = if ok { &envelope["data"] } else { envelope };
    let exit = match (ok, result["status"].as_str()) {
        (true, Some("pass" | "frozen")) => Exit::Success,
        (true, Some("fail")) => Exit::Failure,
        (false, Some("invalid")) => Exit::Invalid,
        (true, Some("inconclusive")) => Exit::Inconclusive,
        (false, Some("error")) => Exit::Operational,
        _ => return Err(Failure::Internal),
    };
    if result["exit_code"] != exit as i32 {
        return Err(Failure::Internal);
    }
    Ok(exit)
}

pub(super) fn run(argv: &[String]) -> Exit {
    #[cfg(all(target_os = "linux", feature = "runtime-local"))]
    if argv.first().is_some_and(|arg| arg == "mcp") {
        return mcp::run(&argv[1..]);
    }
    let started = Instant::now();
    let captured = SystemTime::now();
    let json = argv.iter().any(|arg| arg == "--json");
    let verify = argv
        .first()
        .is_some_and(|arg| matches!(arg.as_str(), "verify" | "investigate"));
    let (operation, handler, args) = select(argv).unwrap_or(("unknown", None, argv));
    let result = match handler {
        Some(handle) => handle(operation, args),
        None if operation == "unknown" => Err(Failure::Invalid),
        None => Arguments::parse(operation, args).and(Err(Failure::Disabled)),
    };
    let (reply, exit) = result
        .and_then(|reply| outcome(&reply.envelope, verify).map(|exit| (reply, exit)))
        .unwrap_or_else(|error| failure(operation, verify, error, started, captured));
    let written = if json {
        output::write(format!("{}\n", reply.envelope))
    } else if reply.envelope["ok"] == true {
        output::write(reply.human)
    } else {
        output::error(&reply.human.into());
        return exit;
    };
    match written {
        Ok(()) => exit,
        Err(_) if verify => Exit::Operational,
        Err(_) => Exit::Failure,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn bare_runtime_selects_the_registered_default() {
        let (name, _, args) = select(&[]).unwrap();
        assert_eq!(name, "discover");
        assert!(args.is_empty());
    }

    #[test]
    fn only_trace_scope_selectors_can_repeat() {
        let valid_options = |op: &str, args: &[String]| Arguments::parse(op, args).is_ok();
        let flags = ["--mfa", "A.one/0", "--mfa=B.two/0"].map(String::from);
        assert!(valid_options("trace.plan", &flags));
        assert!(valid_options("trace.start", &flags));
        assert!(!valid_options("trace.read", &flags));
        assert!(!valid_options(
            "trace.start",
            &["--process=a".into(), "--process=b".into()]
        ));
    }

    #[test]
    fn completed_verdicts_remain_successful_operations() {
        for (status, code, expected) in [
            ("frozen", 0, Exit::Success),
            ("pass", 0, Exit::Success),
            ("fail", 1, Exit::Failure),
            ("inconclusive", 3, Exit::Inconclusive),
        ] {
            let result = json!({"ok": true, "data": {"status": status, "exit_code": code}});
            assert_eq!(outcome(&result, true), Ok(expected));
            assert_eq!(outcome(&result, false), Ok(Exit::Success));
        }
        let mismatch = json!({"ok": true, "data": {"status": "fail", "exit_code": 0}});
        assert_eq!(outcome(&mismatch, true), Err(Failure::Internal));
    }
}
