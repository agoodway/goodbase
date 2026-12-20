use super::{DISPLAY, Failure, Invalid, Operational, RUN, Result};
use serde_json::Value;
use std::{
    io::{Read, Write},
    path::Path,
    process::{Child, Command, Stdio},
    thread,
    time::{Duration, Instant},
};

pub(super) fn invoke(app: &Path, request: Value, deadline: Instant) -> Result<Value> {
    let limit = if request["mode"] == "freeze" {
        RUN + 32
    } else {
        DISPLAY
    };
    let input = request.to_string();
    if input.len() > 2 * 1024 * 1024 {
        return Err(Operational("output_limit"));
    }
    if Instant::now() >= deadline {
        return Err(Operational("timeout"));
    }
    let mut child = Command::new("mix")
        .arg("goodbase.runtime.verify")
        .current_dir(app)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .map_err(|_| Operational("evaluator_unavailable"))?;
    let result = exchange(&mut child, input, limit, deadline);
    if result.is_err() {
        let _ = child.kill();
        let _ = child.wait();
    }
    decode(&result?)
}

// Keep the deadline enforceable even if the helper stops reading a full pipe,
// closes stdout early, or writes a response before consuming the request.
fn exchange(child: &mut Child, input: String, limit: usize, deadline: Instant) -> Result<Vec<u8>> {
    let mut stdin = child.stdin.take().ok_or(Failure::Internal)?;
    let stdout = child.stdout.take().ok_or(Failure::Internal)?;
    let writer = thread::Builder::new()
        .spawn(move || stdin.write_all(input.as_bytes()))
        .map_err(|_| Failure::Internal)?;
    let reader = thread::Builder::new()
        .spawn(move || {
            let mut bytes = Vec::new();
            stdout
                .take(limit as u64 + 1)
                .read_to_end(&mut bytes)
                .map(|_| bytes)
        })
        .map_err(|_| Failure::Internal)?;
    loop {
        let remaining = deadline
            .checked_duration_since(Instant::now())
            .ok_or(Operational("timeout"))?;
        if let Some(status) = child.try_wait().map_err(|_| Failure::Internal)? {
            if !status.success() {
                return Err(Operational("evaluator_unavailable"));
            }
            if reader.is_finished() && writer.is_finished() {
                break;
            }
        }
        thread::sleep(remaining.min(Duration::from_millis(5)));
    }
    let bytes = reader
        .join()
        .ok()
        .and_then(|r| r.ok())
        .ok_or(Failure::Internal)?;
    if bytes.len() > limit {
        return Err(Operational("output_limit"));
    }
    writer
        .join()
        .ok()
        .and_then(|r| r.ok())
        .ok_or(Failure::Internal)?;
    Ok(bytes)
}

fn decode(bytes: &[u8]) -> Result<Value> {
    let line = bytes
        .strip_suffix(b"\n")
        .filter(|s| !s.contains(&b'\n'))
        .ok_or(Failure::Internal)?;
    let mut reply: Value = serde_json::from_slice(line).map_err(|_| Failure::Internal)?;
    if reply["ok"] == true
        && reply["data"].is_object()
        && reply.as_object().is_some_and(|o| o.len() == 2)
    {
        return Ok(reply["data"].take());
    }
    if reply["ok"] != false || reply["schema"] != "gb.runtime.error.v1" {
        return Err(Failure::Internal.into());
    }
    let code = reply["error"]["code"].as_str();
    Err(
        match (reply["status"].as_str(), reply["exit_code"].as_u64(), code) {
            (Some("invalid"), Some(2), Some("invalid_run")) => Invalid("invalid_run"),
            (Some("invalid"), Some(2), Some("invalid_policy")) => Invalid("invalid_policy"),
            (Some("invalid"), Some(2), Some("invalid_manifest")) => Invalid("invalid_manifest"),
            (Some("invalid"), Some(2), Some("invalid_trial")) => Invalid("invalid_trial"),
            (Some("error"), Some(4), Some("evaluator_unavailable")) => {
                Operational("evaluator_unavailable")
            }
            (Some("error"), Some(4), Some("output_limit")) => Operational("output_limit"),
            _ => Failure::Internal.into(),
        },
    )
}
