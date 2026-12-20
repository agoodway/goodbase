use super::{Code, Failure, Reply};
use chrono::{DateTime, SecondsFormat};
use serde_json::{Value, json};
use std::fmt::Write;

pub(in crate::runtime) struct Response {
    envelope: Value,
    error: Option<Code>,
}

pub(in crate::runtime) fn fields(value: &mut Value, keys: &[&str]) -> bool {
    let Some(map) = value.as_object_mut() else {
        return false;
    };
    map.retain(|key, _| keys.contains(&key.as_str()));
    keys.iter().all(|k| map.contains_key(*k))
}

pub(in crate::runtime) fn timestamp(value: &Value) -> bool {
    value.as_str().is_some_and(|s| {
        s.len() == 24
            && DateTime::parse_from_rfc3339(s)
                .is_ok_and(|dt| dt.to_rfc3339_opts(SecondsFormat::Millis, true) == s)
    })
}

fn coverage(value: &mut Value, ok: bool, scope: &str) -> bool {
    if !fields(value, &["scope", "complete", "truncated", "gaps"]) || value["scope"] != scope {
        return false;
    }
    let mut truncated = false;
    let mut other = false;
    let Some(gaps) = value["gaps"].as_array_mut() else {
        return false;
    };
    if gaps.len() > 16 || (!ok && !gaps.is_empty()) {
        return false;
    }
    for gap in gaps.iter_mut() {
        if !fields(gap, &["section", "code", "count"])
            || !(gap["count"].is_null() || gap["count"].is_u64())
        {
            return false;
        }
        if !matches!(
            gap["section"].as_str(),
            Some(
                "discovery"
                    | "instances"
                    | "build_id"
                    | "apps"
                    | "checks"
                    | "nodes"
                    | "supervision"
                    | "processes"
                    | "process"
                    | "components"
                    | "component"
                    | "metrics"
                    | "observation"
                    | "diagnostics"
                    | "verification"
                    | "trace"
                    | "history"
                    | "other"
            )
        ) {
            return false;
        }
        match gap["code"].as_str() {
            Some(
                "sample_limit" | "row_limit" | "byte_limit" | "timeout" | "scan_limit"
                | "discovery_limit",
            ) => truncated = true,
            Some("other") if gap["section"] == "other" && gap["count"].is_null() => other = true,
            Some(
                "process_gone"
                | "unsupported_subtree"
                | "remote_child"
                | "reference_limit"
                | "unavailable"
                | "unsafe_endpoint"
                | "identity_mismatch"
                | "stale_instance"
                | "unsupported_version"
                | "protocol_error"
                | "disconnected"
                | "busy",
            ) => {}
            _ => return false,
        }
    }
    let complete = ok && gaps.is_empty();
    value["complete"] == complete
        && (value["truncated"] == truncated || (other && value["truncated"] == true))
}

fn diagnostic(error: &Value, op: &str) -> Option<Code> {
    let code = Code::parse(error["code"].as_str()?)?;
    let mut expected =
        json!({"code":code.fields().0,"message":code.fields().1,"retryable":code.retryable()});
    match (op, code) {
        ("trace.plan" | "trace.start", Code::ScopeTooBroad) if error.get("field").is_some() => {
            let matched = error["matched"].as_u64()?;
            let limit = error["limit"].as_u64()?;
            if matched <= limit {
                return None;
            }
            expected["field"] = json!("module");
            expected["matched"] = json!(matched);
            expected["limit"] = json!(limit);
        }
        ("diagnose", Code::SnapshotExpired) if error.get("action").is_some() => {
            expected["action"] = json!("capture_again")
        }
        _ => {}
    }
    (error == &expected).then_some(code)
}

impl Response {
    pub(super) fn check(mut envelope: Value, request: &Value) -> Result<Self, Code> {
        let invalid = Code::ProtocolError;
        if !fields(
            &mut envelope,
            &[
                "version",
                "operation",
                "worktree_id",
                "runtime_id",
                "ok",
                "captured_at",
                "duration_ms",
                "coverage",
                "redaction",
                "data",
                "error",
            ],
        ) || envelope["operation"] != request["operation"]
            || !timestamp(&envelope["captured_at"])
            || !envelope["duration_ms"].is_u64()
            || envelope["redaction"] != "summary_v1"
        {
            return Err(invalid);
        }
        if envelope["version"].as_u64().ok_or(invalid)? != 1 {
            return Err(Code::UnsupportedVersion);
        }
        let ok = envelope["ok"].as_bool().ok_or(invalid)?;
        let error = match ok {
            true if envelope["error"].is_null() && envelope["data"].is_object() => None,
            false if envelope["data"].is_null() => Some(
                diagnostic(
                    &envelope["error"],
                    request["operation"].as_str().ok_or(invalid)?,
                )
                .ok_or(invalid)?,
            ),
            _ => return Err(invalid),
        };
        let tree = &envelope["worktree_id"];
        let id = &envelope["runtime_id"];
        let scope = match error {
            Some(Code::IdentityMismatch) if tree.is_null() && id.is_null() => "worktree",
            Some(Code::StaleInstance) if tree == &request["worktree_id"] && id.is_null() => {
                "worktree"
            }
            _ if tree != &request["worktree_id"] || id != &request["runtime_id"] => {
                return Err(Code::IdentityMismatch);
            }
            _ => "local_node",
        };
        if !coverage(&mut envelope["coverage"], ok, scope) {
            return Err(invalid);
        }
        Ok(Self { envelope, error })
    }

    pub(super) fn hello(mut self, id: &str) -> Result<Value, Code> {
        if let Some(code) = self.error {
            return Err(match code {
                Code::Busy
                | Code::Timeout
                | Code::Disconnected
                | Code::Unavailable
                | Code::StaleInstance
                | Code::IdentityMismatch
                | Code::UnsupportedVersion => code,
                _ => Code::ProtocolError,
            });
        }
        let complete = self.envelope["coverage"]["complete"] == true;
        let data = &mut self.envelope["data"];
        if !complete
            || !fields(data, &["started_at", "protocol_versions"])
            || !timestamp(&data["started_at"])
        {
            return Err(Code::ProtocolError);
        }
        if data["protocol_versions"] != json!([1]) {
            return Err(Code::UnsupportedVersion);
        }
        data["runtime_id"] = json!(id);
        Ok(data.take())
    }

    pub(in crate::runtime) fn envelope(&self) -> &Value {
        &self.envelope
    }

    pub(in crate::runtime) fn into_reply(
        mut self,
        project: impl FnOnce(&mut Value) -> bool,
    ) -> Result<Reply, Failure> {
        if self.error.is_none() && !project(&mut self.envelope["data"]) {
            return Err(Failure::Local(
                Code::ProtocolError,
                self.envelope["worktree_id"].as_str().map(str::to_owned),
            ));
        }
        Ok(render(self.envelope))
    }
}

pub(super) fn render(envelope: Value) -> Reply {
    let target = envelope["runtime_id"]
        .as_str()
        .or_else(|| envelope["worktree_id"].as_str())
        .unwrap_or("local");
    let time = envelope["captured_at"].as_str().unwrap_or_default();
    let op = envelope["operation"].as_str().unwrap_or_default();
    let mut human = format!("{op}  {target}  {time}  ");
    if let Some(message) = envelope["error"]["message"].as_str() {
        human.push_str(message);
    } else {
        human.push_str(if envelope["coverage"]["complete"] == true {
            "complete\n"
        } else {
            "partial\n"
        });
        if let Some(gaps) = envelope["coverage"]["gaps"].as_array() {
            for gap in gaps {
                let _ = writeln!(human, "  omitted  {gap}");
            }
        }
        if let Some(data) = envelope["data"].as_object() {
            for (key, value) in data {
                if let Some(rows) = value
                    .as_array()
                    .filter(|r| r.first().is_some_and(Value::is_object))
                {
                    let _ = writeln!(human, "{key}");
                    for row in rows {
                        let _ = writeln!(human, "  {row}");
                    }
                } else {
                    let _ = writeln!(human, "{key}  {value}");
                }
            }
        }
    }
    Reply { envelope, human }
}

#[cfg(test)]
#[test]
fn history_envelopes_preserve_operations_and_identity() {
    let dir = std::path::Path::new("../../app/apps/goodbase_runtime/test/fixtures/history_v1");
    if !dir.exists() {
        return;
    }
    let load = |name: &str| {
        serde_json::from_slice::<Value>(&std::fs::read(dir.join(name)).unwrap()).unwrap()
    };
    let valid = load("valid.json");
    for (id, pair) in valid.as_object().unwrap() {
        let checked = Response::check(pair["response"].clone(), &pair["request"]).expect(id);
        assert_eq!(checked.envelope(), &pair["response"]);
        assert_eq!(checked.error.is_some(), id.ends_with("_error"));
    }
    let invalid = load("invalid.json");
    let wrong = &invalid["wrong_target"];
    assert!(Response::check(wrong["response"].clone(), &wrong["request"]).is_err());
}
