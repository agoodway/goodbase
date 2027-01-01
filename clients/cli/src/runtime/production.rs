mod request;
mod response;
#[cfg(test)]
mod tests;

use super::{Failure, Reply};
use chrono::{DateTime, SecondsFormat, Utc};
use request::{Read, Target};
use serde::Deserialize;
use serde_json::json;
use std::time::{Duration, Instant, SystemTime};
use ureq::{Agent, config::ConfigBuilder, typestate::AgentScope};

pub(super) const HANDLER: Option<super::Handler> = Some(run);

const DEADLINE: Duration = Duration::from_secs(2);
const MAX_BYTES: u64 = 65_536;

pub(super) fn run(operation: &str, args: &[String]) -> Result<Reply, Failure> {
    run_with(operation, args, Target::load)
}

fn run_with(
    operation: &str,
    args: &[String],
    resolve: impl FnOnce(&str, Option<&str>) -> Result<Target, &'static str>,
) -> Result<Reply, Failure> {
    let read = Read::parse(operation, args).ok_or(Failure::Invalid)?;
    let target = resolve(read.env, read.account);
    // Renewing an expired sign-in is not part of the read: cutting it off at
    // the deadline could lose the new tokens.
    let started = Instant::now();
    let result = target.and_then(|target| {
        let remaining = DEADLINE.checked_sub(started.elapsed()).ok_or("deadline")?;
        exchange(&config(remaining).build().new_agent(), &target, &read)
    });
    Ok(if started.elapsed() >= DEADLINE {
        error(operation, "deadline", started)
    } else {
        result.unwrap_or_else(|code| error(operation, code, started))
    })
}

fn config(timeout: Duration) -> ConfigBuilder<AgentScope> {
    Agent::config_builder()
        .https_only(true)
        .proxy(None)
        .max_redirects(0)
        .http_status_as_error(false)
        .timeout_global(Some(timeout))
        .max_response_header_size(16_384)
}

fn transport_error(error: ureq::Error) -> &'static str {
    match error {
        ureq::Error::Timeout(_) => "deadline",
        ureq::Error::BodyExceedsLimit(_) => "protocol_error",
        _ => "transport_error",
    }
}

fn exchange(agent: &Agent, target: &Target, read: &Read) -> Result<Reply, &'static str> {
    let url = format!("{}/api/v1/runtime/production{}", target.origin, read.path);
    let mut response = agent
        .get(url)
        .header("Authorization", target.auth.clone())
        .header(goodbase_client::ACCOUNT_HEADER, target.account.clone())
        .header("X-Runtime-Deployment", read.deployment)
        .header("X-Runtime-Reason", read.reason)
        .header("Cache-Control", "no-store")
        .header("Accept", "application/json")
        .call()
        .map_err(transport_error)?;
    let status = response.status().as_u16();
    match status {
        200 | 400 | 503 => (),
        401 => return Err("unauthenticated"),
        403 => return Err("forbidden"),
        404 => return Err("not_found"),
        409 => return Err("incompatible_version"),
        429 => return Err("rate_limited"),
        504 => return Err("deadline"),
        _ => return Err("protocol_error"),
    }
    let body = response
        .body_mut()
        .with_config()
        .limit(MAX_BYTES)
        .read_to_vec()
        .map_err(transport_error)?;
    if status != 200 {
        return Err(server_error(status, &body));
    }
    response::render(read, &body).ok_or("protocol_error")
}

fn server_error(status: u16, body: &[u8]) -> &'static str {
    #[derive(Deserialize)]
    struct Failed {
        error: Code,
    }
    #[derive(Deserialize)]
    struct Code {
        code: String,
    }
    let parsed = serde_json::from_slice::<Failed>(body).ok();
    match (status, parsed.as_ref().map(|v| v.error.code.as_str())) {
        (400, Some("invalid_cursor")) => "invalid_cursor",
        (400, Some("cursor_expired")) => "cursor_expired",
        (400, _) => "invalid_request",
        (503, Some("audit_unavailable")) => "audit_unavailable",
        (503, Some("store_unavailable")) => "store_unavailable",
        (503, Some("policy_unavailable")) => "policy_unavailable",
        (503, Some("node_unavailable")) => "node_unavailable",
        _ => "unavailable",
    }
}

/// The operation name in the envelope, where the command name uses a hyphen.
fn wire(operation: &str) -> &str {
    match operation {
        "operation-examples" => "operation_examples",
        _ => operation,
    }
}

fn contract(op: &str) -> (&'static str, &'static str) {
    match op {
        "operation_examples" => ("runtime.operation_examples.v1", "prod-operation-v1"),
        _ => ("runtime.production.v1", "prod-v1"),
    }
}

fn scope(op: &str) -> &'static str {
    match op {
        "observations" | "observation" => "production_node",
        "incidents" | "incident" | "operation_examples" => "production_incident",
        _ => "production_directory",
    }
}

pub(super) fn error(operation: &str, code: &'static str, started: Instant) -> Reply {
    let operation = wire(operation);
    let (schema, redaction) = contract(operation);
    let message = match code {
        "configuration" => {
            "Sign in to one HTTPS environment with --scopes api:read, without overrides or an account default. Name the account with --account."
        }
        "unauthenticated" => {
            "Production authentication failed. Run login --scopes api:read with the same --env. A new sign-in has a new grant ID, which a superadmin must approve."
        }
        "forbidden" => {
            "Production access denied. Only a superadmin's sign-in can read, and a superadmin must approve it for this account within the last hour."
        }
        "not_found" => "Production resource unavailable.",
        "incompatible_version" => "Incompatible production Runtime version.",
        "rate_limited" => "Production read limit reached.",
        "deadline" => "Production read deadline expired.",
        "transport_error" => "Production HTTPS request failed.",
        "protocol_error" => "Invalid production Runtime response.",
        "invalid_request" => "Invalid production Runtime request.",
        "invalid_cursor" | "cursor_expired" => "Start a fresh production listing.",
        "node_unavailable" => "Production node unavailable. Rediscover nodes.",
        _ => "Production Runtime unavailable.",
    };
    let retryable = matches!(
        code,
        "rate_limited"
            | "deadline"
            | "transport_error"
            | "unavailable"
            | "audit_unavailable"
            | "store_unavailable"
            | "policy_unavailable"
            | "node_unavailable"
    );
    Reply {
        envelope: json!({
            "version":1,"operation":operation,"ok":false,"profile":"production",
            "schema":schema,"redaction":redaction,"status":"error",
            "request_id":null,"worktree_id":null,"runtime_id":null,"data":null,
            "captured_at": DateTime::<Utc>::from(SystemTime::now()).to_rfc3339_opts(SecondsFormat::Millis,true),
            "duration_ms":started.elapsed().as_millis(),
            "coverage":{"scope":scope(operation),"complete":false,"truncated":false,"gaps":[]},
            "error":{"code":code,"message":message,"retryable":retryable}
        }),
        human: message.into(),
    }
}
