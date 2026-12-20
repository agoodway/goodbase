use super::{contracts::*, local};
use serde_json::{Value, json};
use std::{
    collections::HashMap,
    sync::{
        Mutex,
        atomic::{AtomicBool, Ordering},
    },
    time::Instant,
};

pub(super) fn tools() -> Vec<Tool> {
    vec![
        Tool::new(
            "runtime_discover",
            "List development VMs in the launch checkout.",
            &[],
            inspect,
        ),
        Tool::new(
            "runtime_overview",
            "Read current VM statistics and granted operations.",
            &[],
            inspect,
        ),
        Tool::new(
            "runtime_health",
            "Inspect Runtime health checks.",
            &[],
            inspect,
        ),
        Tool::new(
            "runtime_supervision",
            "Inspect core, web or all roots at depth 0–2, limit 1–100.",
            &[
                ("root", "string"),
                ("depth", "integer"),
                ("limit", "integer"),
            ],
            inspect,
        ),
        Tool::new(
            "runtime_processes",
            "Rank processes by queue, memory or reductions, limit 1–100.",
            &[("sort", "string"), ("limit", "integer")],
            inspect,
        ),
        Tool::new(
            "runtime_process",
            "Inspect a process by its pr_ handle.",
            &[("id", "string!")],
            inspect,
        ),
        Tool::new(
            "runtime_components",
            "List registered Runtime components.",
            &[],
            inspect,
        ),
        Tool::new(
            "runtime_component",
            "Read a registered component by its namespaced ID.",
            &[("id", "string!")],
            inspect,
        ),
    ]
}
fn inspect(name: &str, args: Value, ctx: &CallContext) -> ToolResult {
    match name.strip_prefix("runtime_").ok_or(INVALID)? {
        "discover" => ctx.client.discover(),
        op => ctx.call(op, args),
    }
}

pub(super) fn select<'a>(
    policy: &'a Policy,
    supplied: Option<&'a str>,
) -> Result<&'a str, ToolError> {
    let id = supplied.or(policy.instance.as_deref()).ok_or(INVALID)?;
    if !local::handle(id, "ri_") || policy.instance.as_deref().is_some_and(|pin| pin != id) {
        return Err(INVALID);
    }
    Ok(id)
}

pub(super) struct Wire<'a> {
    pub worktree: &'a str,
    pub pin: Option<&'a str>,
    pub deadline: Instant,
}
impl RuntimeClient for Wire<'_> {
    fn discover(&self) -> ToolResult {
        super::invoke(
            self.worktree,
            self.pin.unwrap_or_default(),
            "discover",
            json!({}),
            self.deadline,
            |_| false,
        )
    }
    fn call(&self, id: &str, op: &str, params: Value) -> ToolResult {
        super::invoke(
            self.worktree,
            id,
            op,
            params.clone(),
            self.deadline,
            |data| super::history::validate(op, &params, data),
        )
    }
}

#[derive(Default)]
pub(super) struct Targets {
    reserve_stop: bool,
    grants: Mutex<HashMap<String, Vec<Value>>>,
    pending: Mutex<HashMap<String, u8>>,
}

impl Targets {
    pub fn new(policy: &Policy) -> Self {
        Self {
            reserve_stop: policy.observe,
            ..Default::default()
        }
    }
}

pub(super) struct Client<'a> {
    wire: &'a dyn RuntimeClient,
    targets: &'a Targets,
    cancelled: &'a AtomicBool,
    deadline: Instant,
}
impl<'a> Client<'a> {
    pub fn new(
        wire: &'a dyn RuntimeClient,
        targets: &'a Targets,
        cancelled: &'a AtomicBool,
        deadline: Instant,
    ) -> Self {
        Self {
            wire,
            targets,
            cancelled,
            deadline,
        }
    }
    fn check(&self) -> Result<(), ToolError> {
        if self.cancelled.load(Ordering::Relaxed) {
            Err(ToolError("cancelled"))
        } else if Instant::now() >= self.deadline {
            Err(ToolError("timeout"))
        } else {
            Ok(())
        }
    }
    // A discovery may issue hello to any VM, so reserve one slot on each.
    fn limited(&self, id: &str, op: &str, request: impl FnOnce() -> ToolResult) -> ToolResult {
        self.check()?;
        let mut slots = self.targets.pending.lock().unwrap();
        let discoveries = slots.get("").copied().unwrap_or_default();
        let calls = if id.is_empty() {
            slots
                .iter()
                .filter(|(k, _)| !k.is_empty())
                .map(|(_, n)| *n)
                .max()
        } else {
            slots.get(id).copied()
        };
        let limit = if self.targets.reserve_stop && super::HISTORY.contains(&op) {
            1
        } else {
            2
        };
        if discoveries + calls.unwrap_or_default() >= limit {
            return Err(ToolError("busy"));
        }
        *slots.entry(id.into()).or_default() += 1;
        drop(slots);
        let result = request();
        let mut slots = self.targets.pending.lock().unwrap();
        let count = slots.get_mut(id).unwrap();
        *count -= 1;
        if *count == 0 {
            slots.remove(id);
        }
        result
    }
    fn checked(&self, id: &str, op: &str, params: Value) -> ToolResult {
        self.check()?;
        let reply = self.wire.call(id, op, params)?;
        if reply["runtime_id"] != id {
            return Err(ToolError("identity_mismatch"));
        }
        Ok(reply)
    }
    fn dispatch(&self, id: &str, op: &str, params: Value) -> ToolResult {
        let cached = self.targets.grants.lock().unwrap().get(id).cloned();
        let ops = if let Some(ops) = cached.filter(|_| op != "overview") {
            ops
        } else {
            let overview = self.checked(id, "overview", json!({}))?;
            let ops = overview["data"]["operations"]
                .as_array()
                .ok_or(ToolError("protocol_error"))?
                .clone();
            let mut grants = self.targets.grants.lock().unwrap();
            if grants.len() >= 64 {
                grants.clear();
            }
            grants.insert(id.into(), ops.clone());
            if op == "overview" {
                return Ok(overview);
            }
            ops
        };
        if !ops.iter().any(|v| v == op) {
            return Err(ToolError("unsupported"));
        }
        self.checked(id, op, params)
    }
}
impl RuntimeClient for Client<'_> {
    fn discover(&self) -> ToolResult {
        let reply = self.limited("", "discover", || self.wire.discover())?;
        let rows = reply["data"]["instances"]
            .as_array()
            .ok_or(ToolError("protocol_error"))?;
        let instances = rows
            .iter()
            .map(|row| {
                json!({
                  "runtime_id":row["runtime_id"], "started_at":row["started_at"],
                  "protocol_versions":row["protocol_versions"]
                })
            })
            .collect::<Vec<_>>();
        Ok(json!({"instances":instances}))
    }
    fn call(&self, id: &str, op: &str, params: Value) -> ToolResult {
        if !local::handle(id, "ri_") {
            return Err(INVALID);
        }
        let result = self.limited(id, op, || self.dispatch(id, op, params));
        if matches!(
            result,
            Err(ToolError(
                "stale_instance"
                    | "identity_mismatch"
                    | "access_denied"
                    | "forbidden"
                    | "invalid_worktree"
                    | "disconnected"
                    | "not_running"
            ))
        ) {
            self.targets.grants.lock().unwrap().remove(id);
        }
        result
    }
}
#[cfg(test)]
mod tests {
    use super::super::test_support::Fake;
    use super::*;
    use std::time::Duration;
    const ID: &str = "ri_7946ced45017407cabb113734120fced";
    fn overview() -> Value {
        json!({"runtime_id":ID,"data":{"operations":["overview","health","supervision","processes","process","components","component"]}})
    }
    #[test]
    fn explicit_selection_and_forged_arguments() {
        let mut policy = Policy::default();
        assert_eq!(select(&policy, None), Err(INVALID));
        assert_eq!(select(&policy, Some("--worktree")), Err(INVALID));
        policy.instance = Some(ID.into());
        assert_eq!(select(&policy, None), Ok(ID));
        assert_eq!(
            select(&policy, Some("ri_00000000000000000000000000000000")),
            Err(INVALID)
        );
        for tool in tools() {
            assert_eq!(tool.validate(&json!({"worktree":"/other"})), Err(INVALID));
        }
    }
    #[test]
    fn no_vm_or_ambiguous_discovery_never_auto_selects() {
        let f = Fake::default();
        let state = Targets::default();
        let cancelled = AtomicBool::new(false);
        let client = Client::new(
            &f,
            &state,
            &cancelled,
            Instant::now() + Duration::from_secs(1),
        );
        let row = json!({"runtime_id":ID,"started_at":"time","protocol_versions":[1],"socket":"/private"});
        for rows in [json!([]), json!([row, row])] {
            f.replies
                .lock()
                .unwrap()
                .push_back(Ok(json!({"data":{"instances":rows}})));
            let result = client.discover().unwrap();
            assert_eq!(
                result["instances"].as_array().unwrap().len(),
                rows.as_array().unwrap().len()
            );
            assert!(!result.to_string().contains("private"));
            assert_eq!(client.call("", "health", json!({})), Err(INVALID));
        }
        assert_eq!(f.calls.lock().unwrap().len(), 2);
    }
    #[test]
    fn active_sessions_leave_space_for_stops() {
        let fake = Fake::default();
        let targets = Targets::new(&Policy {
            observe: true,
            ..Default::default()
        });
        let cancelled = AtomicBool::new(false);
        let client = Client::new(
            &fake,
            &targets,
            &cancelled,
            Instant::now() + Duration::from_secs(1),
        );
        let result = client.limited(ID, "history.page", || {
            assert_eq!(
                client.call(ID, "history.page", json!({})),
                Err(ToolError("busy"))
            );
            client.limited(ID, "trace.stop", || Ok(Value::Null))
        });
        assert_eq!(result, Ok(Value::Null));
    }
    #[test]
    fn two_vm_slots_include_discovery() {
        let fake = Fake::default();
        let targets = Targets::default();
        let cancelled = AtomicBool::new(false);
        let client = Client::new(
            &fake,
            &targets,
            &cancelled,
            Instant::now() + Duration::from_secs(1),
        );
        let result = client.limited(ID, "health", || {
            client.limited(ID, "health", || {
                assert_eq!(client.discover(), Err(ToolError("busy")));
                assert_eq!(
                    client.call(ID, "overview", json!({})),
                    Err(ToolError("busy"))
                );
                client.limited("other", "health", || Ok(Value::Null))
            })
        });
        assert_eq!(result, Ok(Value::Null));
        assert!(targets.pending.lock().unwrap().is_empty());
    }
    #[test]
    fn capability_identity_and_busy() {
        let f = Fake::default();
        let state = Targets::default();
        let cancelled = AtomicBool::new(false);
        let client = Client::new(
            &f,
            &state,
            &cancelled,
            Instant::now() + Duration::from_secs(1),
        );
        let mut wrong = overview();
        wrong["runtime_id"] = json!("other");
        f.replies.lock().unwrap().extend([
            Err(ToolError("invalid_worktree")),
            Ok(wrong),
            Ok(overview()),
            Err(ToolError("busy")),
            Err(ToolError("access_denied")),
            Err(ToolError("stale_instance")),
        ]);
        for code in [
            "invalid_worktree",
            "identity_mismatch",
            "unsupported",
            "busy",
            "access_denied",
            "stale_instance",
        ] {
            let op = if code == "unsupported" {
                "history.status"
            } else {
                "health"
            };
            assert_eq!(client.call(ID, op, json!({})), Err(ToolError(code)));
        }
        assert_eq!(f.calls.lock().unwrap().last().unwrap().1, "overview");
        cancelled.store(true, Ordering::Relaxed);
        assert_eq!(
            client.call(ID, "health", json!({})),
            Err(ToolError("cancelled"))
        );
    }
    #[test]
    fn inspection_registry() {
        let f = Fake::default();
        let ctx = CallContext {
            client: &f,
            session: &Session::default(),
            policy: &Policy::default(),
            instance: ID,
            cancelled: Default::default(),
            deadline: Instant::now() + Duration::from_secs(1),
        };
        for tool in tools() {
            let op = tool.name.strip_prefix("runtime_").unwrap();
            let args = match op {
                "component" => json!({"id":"core.repo"}),
                "process" => json!({"id":"pr_7946ced45017407cabb113734120fced"}),
                _ => json!({}),
            };
            tool.validate(&args).unwrap();
            let reply = json!({"operation":op,"data":{}});
            f.replies.lock().unwrap().push_back(Ok(reply.clone()));
            assert_eq!(tool.call(args, &ctx), Ok(reply));
            assert_eq!(f.calls.lock().unwrap().last().unwrap().1, op);
        }
    }
}
