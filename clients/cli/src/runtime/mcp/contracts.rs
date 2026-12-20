use serde_json::Value;
use std::{
    collections::HashMap,
    sync::{Arc, Mutex, atomic::AtomicBool},
    time::Instant,
};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ToolError(pub &'static str);
pub const INVALID: ToolError = ToolError("invalid_request");
pub type ToolResult = Result<Value, ToolError>;

#[derive(Default, Clone)]
pub struct Policy {
    pub worktree: String,
    pub instance: Option<String>,
    pub observe: bool,
    pub trace: bool,
}

pub trait RuntimeClient: Send + Sync {
    fn discover(&self) -> ToolResult;
    fn call(&self, instance: &str, op: &str, params: Value) -> ToolResult;
}
#[derive(Default)]
pub struct Session {
    pub salt: std::sync::OnceLock<[u8; 32]>,
    pub handles: Mutex<HashMap<String, Value>>,
    pub cursors: Mutex<HashMap<String, (Instant, Value)>>,
}
pub struct CallContext<'a> {
    pub client: &'a dyn RuntimeClient,
    pub session: &'a Session,
    pub policy: &'a Policy,
    pub deadline: Instant,
    pub cancelled: Arc<AtomicBool>,
    pub instance: &'a str,
}
impl CallContext<'_> {
    pub fn call(&self, op: &str, params: Value) -> ToolResult {
        if self.cancelled.load(std::sync::atomic::Ordering::Relaxed) {
            return Err(ToolError("cancelled"));
        }
        if Instant::now() >= self.deadline {
            return Err(ToolError("timeout"));
        }
        self.client.call(self.instance, op, params)
    }
}
pub struct Tool {
    pub name: &'static str,
    pub description: &'static str,
    pub schema: Value,
    pub run: fn(&str, Value, &CallContext) -> ToolResult,
}
impl Tool {
    pub fn call(&self, args: Value, ctx: &CallContext) -> ToolResult {
        (self.run)(self.name, args, ctx)
    }
}

impl Tool {
    /// Fields use JSON schema primitive names. A trailing ! makes a field required.
    pub fn new(
        name: &'static str,
        description: &'static str,
        fields: &[(&str, &str)],
        run: fn(&str, Value, &CallContext) -> ToolResult,
    ) -> Self {
        let mut properties = serde_json::Map::new();
        let mut required = Vec::new();
        if name != "runtime_discover" {
            properties.insert("instance".into(),serde_json::json!({"type":"string","description":"Runtime ID from runtime_discover. Required unless pinned at launch."}));
        }
        for (key, kind) in fields {
            if kind.ends_with('!') {
                required.push(*key);
            }
            let ty = kind.trim_end_matches('!');
            let spec = if ty == "array" {
                serde_json::json!({"type":"array","items":{"type":"string"},"minItems":1,"maxItems":32})
            } else {
                serde_json::json!({"type":ty})
            };
            properties.insert((*key).into(), spec);
        }
        Self {
            name,
            description,
            run,
            schema: serde_json::json!({"type":"object","properties":properties,"required":required,"additionalProperties":false}),
        }
    }

    pub fn validate(&self, args: &Value) -> Result<(), ToolError> {
        let obj = args.as_object().ok_or(INVALID)?;
        for (key, val) in obj {
            let ok = match self.schema["properties"][key]["type"].as_str() {
                Some("string") => val
                    .as_str()
                    .is_some_and(|v| !v.is_empty() && v.len() <= 4096),
                Some("integer") => val.is_u64(),
                Some("boolean") => val.is_boolean(),
                Some("array") => val.as_array().is_some_and(|a| {
                    (1..=32).contains(&a.len())
                        && a.iter()
                            .all(|x| x.as_str().is_some_and(|s| !s.is_empty() && s.len() <= 256))
                }),
                _ => false,
            };
            if !ok {
                return Err(INVALID);
            }
        }
        if self.schema["required"]
            .as_array()
            .unwrap()
            .iter()
            .any(|k| !obj.contains_key(k.as_str().unwrap()))
        {
            return Err(INVALID);
        }
        Ok(())
    }
}

#[test]
fn closed_tool_schema_rejects_unknown_flags() {
    let tool = Tool::new(
        "runtime_process",
        "Inspect",
        &[("id", "string!")],
        |_, _, _| unreachable!(),
    );
    for bad in [
        serde_json::json!({}),
        serde_json::json!({"id":1}),
        serde_json::json!({"id":"a","worktree":"/other"}),
    ] {
        assert_eq!(tool.validate(&bad), Err(INVALID));
    }
    assert!(
        tool.validate(&serde_json::json!({"instance":"ri_a","id":"a"}))
            .is_ok()
    );
}
