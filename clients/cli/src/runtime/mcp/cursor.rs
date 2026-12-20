use super::contracts::*;
use serde_json::Value;
use std::{io::Read, time::Instant};

pub(super) fn save(ctx: &CallContext, state: Value) -> Result<String, ToolError> {
    let mut bytes = [0u8; 16];
    std::fs::File::open("/dev/urandom")
        .and_then(|mut f| f.read_exact(&mut bytes))
        .map_err(|_| ToolError("unavailable"))?;
    let key = format!("mcp_{:032x}", u128::from_ne_bytes(bytes));
    let mut cache = ctx
        .session
        .cursors
        .lock()
        .map_err(|_| ToolError("unavailable"))?;
    cache.retain(|_, (time, _)| time.elapsed().as_secs() < 60);
    let size = state.to_string().len();
    if size > 4 * 1024 * 1024 {
        return Err(ToolError("result_too_large"));
    }
    while cache.len() >= 64
        || cache
            .values()
            .map(|(_, v)| v.to_string().len())
            .sum::<usize>()
            + size
            > 4 * 1024 * 1024
    {
        let first = cache.iter().min_by_key(|(_, v)| v.0).unwrap().0.clone();
        cache.remove(&first);
    }
    cache.insert(key.clone(), (Instant::now(), state));
    Ok(key)
}
pub(super) fn take(ctx: &CallContext, key: &str, name: &str, filters: &Value) -> ToolResult {
    let mut cache = ctx
        .session
        .cursors
        .lock()
        .map_err(|_| ToolError("unavailable"))?;
    let (time, v) = cache.get(key).ok_or(ToolError("cursor_expired"))?;
    if time.elapsed().as_secs() >= 60
        || v["instance"] != ctx.instance
        || v["filters"] != *filters
        || v["name"] != name
    {
        return Err(ToolError("cursor_expired"));
    }
    // Buffered rows can satisfy the whole next page without another VM read.
    // Recheck that this exact generation is still alive before releasing them.
    let buffered = v["streams"].as_object().is_some_and(|streams| {
        streams
            .values()
            .any(|s| s["rows"].as_array().is_some_and(|rows| !rows.is_empty()))
    });
    if buffered {
        drop(cache);
        ctx.call("overview", serde_json::json!({}))?;
        cache = ctx
            .session
            .cursors
            .lock()
            .map_err(|_| ToolError("unavailable"))?;
    }
    cache
        .remove(key)
        .map(|(_, state)| state)
        .ok_or(ToolError("cursor_expired"))
}
