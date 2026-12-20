use super::projection;
use crate::runtime::{
    Arguments, Failure, Reply,
    local::{self, Options},
};
use serde_json::{Value, json};

pub(super) fn run(op: &str, args: &[String]) -> Result<Reply, Failure> {
    let parsed = Arguments::parse(op, args)?;
    let options = Options::new(&parsed);
    let params = parse(op, &parsed)?;
    let session = options.pin()?;
    let response = session.call(op, params.clone())?;
    response.into_reply(|data| projection::validate(op, &params, data))
}

pub(super) fn observation_epoch(id: &str) -> Option<&str> {
    let (epoch, trial) = id.strip_prefix("obs_")?.split_once('_')?;
    (local::handle(epoch, "") && local::handle(trial, "")).then_some(epoch)
}

pub(super) fn label(s: &str) -> bool {
    (1..=96).contains(&s.len()) && !s.chars().any(char::is_control)
}

fn base64url(s: &str) -> bool {
    s.bytes()
        .all(|b| b.is_ascii_alphanumeric() || b"-_".contains(&b))
}

pub(super) fn token(s: &str) -> bool {
    (1..=2048).contains(&s.len()) && s.split('.').all(base64url)
}

fn number(raw: &str, min: u32, max: u32) -> Result<Value, Failure> {
    raw.parse::<u32>()
        .ok()
        .filter(|n| (min..=max).contains(n) && raw.bytes().all(|b| b.is_ascii_digit()))
        .map(Value::from)
        .ok_or(Failure::Invalid)
}

fn parse(op: &str, args: &Arguments) -> Result<Value, Failure> {
    let mut params = json!({});
    if matches!(op, "observe.get" | "observe.stop" | "observe.events") {
        let id = args.id.ok_or(Failure::Invalid)?;
        observation_epoch(id).ok_or(Failure::Invalid)?;
        params["observation_id"] = json!(id);
    }
    for &(flag, value) in &args.flags {
        if flag == "--window" {
            params["window"] = json!(true);
            continue;
        }
        let key = flag.strip_prefix("--").ok_or(Failure::Invalid)?;
        params[key.replace('-', "_")] = match (op, key) {
            ("observe.start", "ttl-ms") => number(value, 1000, 300_000)?,
            ("observe.start", "grace-ms") => number(value, 0, 5000)?,
            ("observe.start", "key") if (1..=64).contains(&value.len()) && token(value) => {
                json!(value)
            }
            ("observe.start", "view" | "event") if label(value) && value != "other" => json!(value),
            // A canonical 128-bit base64url tag has four zero padding bits.
            ("observe.start", "tab")
                if value.len() == 22
                    && base64url(value)
                    && value.ends_with(['A', 'Q', 'g', 'w']) =>
            {
                json!(value)
            }
            ("observe.recent", "since-ms") => number(value, 1, 300_000)?,
            ("observe.recent" | "observe.events", "limit") => number(value, 1, 200)?,
            ("observe.recent" | "observe.events", "root") if local::handle(value, "root_") => {
                json!(value)
            }
            ("observe.recent" | "observe.events", "kind") if projection::public_kind(value) => {
                json!(value)
            }
            ("observe.recent" | "observe.events", "cursor" | "snapshot") if token(value) => {
                json!(value)
            }
            _ => return Err(Failure::Invalid),
        };
    }
    let has = |key: &str| params.get(key).is_some();
    if op == "observe.start" {
        let targeted = ["tab", "view", "event"]
            .into_iter()
            .filter(|key| has(key))
            .count();
        if !matches!((has("window"), targeted), (true, 0) | (false, 3)) {
            return Err(Failure::Invalid);
        }
    }
    if (op == "observe.recent" && !has("since_ms")) || (has("cursor") && has("snapshot")) {
        return Err(Failure::Invalid);
    }
    Ok(params)
}
