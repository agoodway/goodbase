use super::{render, schema};
use crate::runtime::{
    Arguments, Failure, Reply,
    local::{Options, handle},
};
use serde_json::{Value, json};

pub(super) fn run(op: &str, args: &[String]) -> Result<Reply, Failure> {
    let parsed = Arguments::parse(op, args)?;
    let options = Options::new(&parsed);
    let params = parse(&parsed)?;
    let session = options.pin()?;
    let response = session.call(op, params.clone())?;
    let mut reply =
        response.into_reply(|data| schema::report(data, session.runtime_id(), &params))?;
    if reply.envelope["ok"] == true && !args.iter().any(|s| s == "--json") {
        reply.human = render::human(&reply.envelope);
    }
    Ok(reply)
}

pub(super) fn epoch(id: &str) -> Option<&str> {
    let (epoch, trial) = id.strip_prefix("obs_")?.split_once('_')?;
    (handle(epoch, "") && handle(trial, "")).then_some(epoch)
}

fn parse(args: &Arguments) -> Result<Value, Failure> {
    let mut params = json!({});
    for &(flag, value) in &args.flags {
        match flag {
            "--observation" if epoch(value).is_some() => params["observation_id"] = json!(value),
            "--snapshot" if handle(value, "rev_") => params["revision"] = json!(value),
            "--focus" if handle(value, "ev_") || handle(value, "root_") => {
                params["focus"] = json!(value)
            }
            "--limit" if value.bytes().all(|b| b.is_ascii_digit()) => {
                let limit = value
                    .parse::<u8>()
                    .ok()
                    .filter(|n| (1..=50).contains(n))
                    .ok_or(Failure::Invalid)?;
                params["limit"] = json!(limit);
            }
            _ => return Err(Failure::Invalid),
        }
    }
    if params.get("observation_id").is_none() {
        return Err(Failure::Invalid);
    }
    Ok(params)
}
