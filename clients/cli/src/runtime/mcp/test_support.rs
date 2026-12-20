use super::contracts::*;
use serde_json::Value;
use std::{collections::VecDeque, sync::Mutex};
#[derive(Default)]
pub struct Fake {
    pub calls: Mutex<Vec<(String, String, Value)>>,
    pub replies: Mutex<VecDeque<ToolResult>>,
}
impl RuntimeClient for Fake {
    fn discover(&self) -> ToolResult {
        self.call("", "discover", serde_json::json!({}))
    }
    fn call(&self, id: &str, op: &str, p: Value) -> ToolResult {
        self.calls.lock().unwrap().push((id.into(), op.into(), p));
        self.replies
            .lock()
            .unwrap()
            .pop_front()
            .expect("unexpected Runtime call")
    }
}

pub fn context<'a>(client: &'a Fake, session: &'a Session, policy: &'a Policy) -> CallContext<'a> {
    CallContext {
        client,
        session,
        policy,
        deadline: std::time::Instant::now() + std::time::Duration::from_secs(2),
        cancelled: Default::default(),
        instance: "ri_a",
    }
}
