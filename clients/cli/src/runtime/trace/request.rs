use super::{projection, render};
use crate::runtime::{
    Arguments, Failure, Reply,
    local::{Options, handle},
};
use serde_json::{Value, json};
use std::{fs::File, io::Read};

pub(super) fn run(op: &str, args: &[String]) -> Result<Reply, Failure> {
    let scoped = matches!(op, "trace.plan" | "trace.start");
    let parsed = Arguments::parse(op, args)?;
    let options = Options::new(&parsed);
    let params = if scoped {
        scope(op, &parsed)?
    } else {
        lookup(op, &parsed)?
    };
    let session = options.pin()?;
    let response = session.call(op, params.clone())?;
    let mut reply = response
        .into_reply(|data| projection::validate(op, &params, session.runtime_id(), data))?;
    if !args.iter().any(|arg| arg == "--json") {
        render::human(&mut reply);
    }
    Ok(reply)
}

pub(super) fn observation_epoch(id: &str) -> Option<&str> {
    let (epoch, suffix) = id.strip_prefix("obs_")?.split_once('_')?;
    (handle(epoch, "") && handle(suffix, "")).then_some(epoch)
}

pub(super) fn token(s: &str, cursor: bool) -> bool {
    let max = if cursor { 2048 } else { 64 };
    (1..=max).contains(&s.len())
        && s.bytes().all(|b| {
            b.is_ascii_alphanumeric() || b"-_".contains(&b) || (cursor && b".=".contains(&b))
        })
}

fn identifier(s: &str) -> bool {
    s.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_')
}

fn module(s: &str) -> bool {
    s.len() <= 256
        && s.split('.').all(|part| {
            part.as_bytes().first().is_some_and(u8::is_ascii_uppercase) && identifier(part)
        })
}

pub(super) fn mfa(s: &str) -> bool {
    let Some((name, arity)) = s.rsplit_once('/') else {
        return false;
    };
    let Some((owner, function)) = name.rsplit_once('.') else {
        return false;
    };
    let function = function.strip_suffix(['?', '!']).unwrap_or(function);
    s.len() <= 256
        && module(owner)
        && matches!(function.as_bytes().first(), Some(b'a'..=b'z' | b'_'))
        && identifier(function)
        && arity.parse::<u8>().is_ok_and(|n| n.to_string() == arity)
}

fn request_id() -> Result<String, Failure> {
    let mut bytes = [0; 16];
    File::open("/dev/urandom")
        .and_then(|mut f| f.read_exact(&mut bytes))
        .map_err(|_| Failure::Internal)?;
    Ok(format!("req_{:032x}", u128::from_be_bytes(bytes)))
}

fn number(raw: &str, min: u32, max: u32) -> Result<Value, Failure> {
    raw.parse::<u32>()
        .ok()
        .filter(|n| (min..=max).contains(n) && raw.bytes().all(|b| b.is_ascii_digit()))
        .map(Value::from)
        .ok_or(Failure::Invalid)
}

fn scope(op: &str, args: &Arguments) -> Result<Value, Failure> {
    let mut params = json!({});
    let mut modules = Vec::new();
    let mut mfas = Vec::new();
    for &pair in &args.flags {
        match pair {
            ("--observation", v) if observation_epoch(v).is_some() => {
                params["observation_id"] = json!(v)
            }
            ("--process", v) if handle(v, "pr_") => params["process_id"] = json!(v),
            ("--view", v) if handle(v, "lv_") => params["view_id"] = json!(v),
            ("--module", v) if module(v) => modules.push(v),
            ("--mfa", v) if mfa(v) => mfas.push(v),
            ("--duration-ms", v) => params["duration_ms"] = number(v, 100, 15000)?,
            ("--max-events", v) => params["max_events"] = number(v, 1, 500)?,
            ("--request-id", v) if op == "trace.start" && token(v, false) => {
                params["request_id"] = json!(v)
            }
            _ => return Err(Failure::Invalid),
        }
    }
    if params["observation_id"].is_null()
        || params["view_id"].is_null() == params["process_id"].is_null()
        || !(1..=16).contains(&(modules.len() + mfas.len()))
    {
        return Err(Failure::Invalid);
    }
    if !modules.is_empty() {
        params["modules"] = json!(modules);
    }
    if !mfas.is_empty() {
        params["mfas"] = json!(mfas);
    }
    if op == "trace.start" && params["request_id"].is_null() {
        params["request_id"] = json!(request_id()?);
    }
    let frame = json!({"version":1,"operation":op,"params":params,"budget_ms":1000,
        "worktree_id":"wt_".to_owned()+&"0".repeat(64),"runtime_id":"ri_".to_owned()+&"0".repeat(32)});
    if frame.to_string().len() > 4096 {
        return Err(Failure::Invalid);
    }
    Ok(params)
}

fn lookup(op: &str, args: &Arguments) -> Result<Value, Failure> {
    let id = args
        .id
        .filter(|s| handle(s, "tr_"))
        .ok_or(Failure::Invalid)?;
    let mut params = json!({"trace_id":id});
    for &pair in &args.flags {
        match (op, pair) {
            ("trace.read", ("--limit", v)) => params["limit"] = number(v, 1, 100)?,
            ("trace.read", ("--cursor", v)) if token(v, true) => params["cursor"] = json!(v),
            _ => return Err(Failure::Invalid),
        }
    }
    Ok(params)
}
