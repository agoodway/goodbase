mod endpoint;
mod error;
mod frame;
mod response;

use super::{Failure, Reply};
use chrono::{DateTime, SecondsFormat, Utc};
use endpoint::Worktree;
pub(super) use endpoint::umbrella;
pub(super) use error::Code;
pub(super) use response::{Response, fields, timestamp};
use serde_json::{Value, json};
use std::{
    path::PathBuf,
    thread,
    time::{Duration, Instant, SystemTime},
};

pub(super) struct Options {
    worktree: Option<PathBuf>,
    instance: Option<String>,
    started: Instant,
    captured: SystemTime,
    deadline: Instant,
}

pub(super) use super::handle;

impl Options {
    pub(super) fn new(args: &super::Arguments) -> Self {
        let started = Instant::now();
        Self {
            worktree: args.worktree.map(PathBuf::from),
            instance: args.instance.map(String::from),
            started,
            captured: SystemTime::now(),
            deadline: started + Duration::from_millis(args.timeout_ms),
        }
    }

    pub(super) fn worktree(&self) -> Option<&std::path::Path> {
        self.worktree.as_deref()
    }

    pub(super) fn instance(&self) -> Option<&str> {
        self.instance.as_deref()
    }

    pub(super) fn with_deadline(mut self, deadline: Instant) -> Self {
        self.deadline = self.deadline.min(deadline);
        self
    }

    fn resolve(&self) -> Result<Worktree, Failure> {
        frame::remaining(self.deadline).map_err(|code| Failure::Local(code, None))?;
        let tree = Worktree::resolve(self.worktree())?;
        frame::remaining(self.deadline).map_err(|code| tree.failure(code))?;
        Ok(tree)
    }

    pub(super) fn pin(self) -> Result<Session, Failure> {
        let tree = self.resolve()?;
        let id = match self.instance() {
            Some(id) => id.to_owned(),
            None => {
                let scan = self.scan(&tree)?;
                if let Some((error, _)) = scan.gaps.first() {
                    return Err(tree.failure(*error));
                }
                match scan.instances.as_slice() {
                    [] => return Err(tree.failure(Code::NotRunning)),
                    [row] => row["runtime_id"]
                        .as_str()
                        .ok_or(Failure::Internal)?
                        .to_owned(),
                    _ => return Err(tree.failure(Code::AmbiguousInstance)),
                }
            }
        };
        Ok(Session {
            tree,
            id,
            deadline: self.deadline,
        })
    }

    fn scan(&self, tree: &Worktree) -> Result<Scan, Failure> {
        let ids = match self.instance() {
            Some(id) => vec![id.to_owned()],
            None => tree.candidates().map_err(|code| tree.failure(code))?,
        };
        let mut scan = Scan::default();
        for batch in ids.chunks(4) {
            frame::remaining(self.deadline).map_err(|code| tree.failure(code))?;
            let results = thread::scope(|scope| {
                let jobs: Vec<_> = batch
                    .iter()
                    .map(|id| {
                        thread::Builder::new().spawn_scoped(scope, move || {
                            let deadline = self
                                .deadline
                                .min(Instant::now() + Duration::from_millis(150));
                            match tree.request(id, deadline, "hello", json!({})) {
                                Err(Code::StaleInstance) if self.instance.is_none() => Ok(None),
                                result => result?.hello(id).map(Some),
                            }
                        })
                    })
                    .collect();
                jobs.into_iter()
                    .map(|job| {
                        job.ok()
                            .and_then(|j| j.join().ok())
                            .unwrap_or(Err(Code::Unavailable))
                    })
                    .collect::<Vec<_>>()
            });
            for result in results {
                match result {
                    Ok(Some(row)) => scan.instances.push(row),
                    Ok(None) => scan.stale += 1,
                    Err(code) => scan.gap(code),
                }
            }
        }
        frame::remaining(self.deadline).map_err(|code| tree.failure(code))?;
        if scan.instances.is_empty()
            && let Some((code, _)) = scan.gaps.first()
        {
            return Err(tree.failure(*code));
        }
        Ok(scan)
    }

    pub(super) fn discover(self) -> Result<Reply, Failure> {
        let tree = self.resolve()?;
        let scan = self.scan(&tree)?;
        let gaps: Vec<_> = scan
            .gaps
            .iter()
            .map(
                |(code, count)| json!({"section":"discovery","code":code.fields().0,"count":count}),
            )
            .collect();
        let truncated = scan.gaps.iter().any(|(code, _)| *code == Code::Timeout);
        let envelope = json!({
            "version": 1, "operation": "discover", "ok": true,
            "worktree_id": tree.id, "runtime_id": null,
            "captured_at":DateTime::<Utc>::from(self.captured).to_rfc3339_opts(SecondsFormat::Millis,true),
            "duration_ms":self.started.elapsed().as_millis(),
            "redaction":"summary_v1","error":null,
            "coverage": {
                "scope": "worktree", "complete": gaps.is_empty(),
                "truncated": truncated, "gaps": gaps
            },
            "data":{"instances":scan.instances,"stale_count":scan.stale}
        });
        Ok(response::render(envelope))
    }
}

#[derive(Default)]
struct Scan {
    instances: Vec<Value>,
    stale: usize,
    gaps: Vec<(Code, usize)>,
}

impl Scan {
    fn gap(&mut self, code: Code) {
        if let Some((_, count)) = self.gaps.iter_mut().find(|(existing, _)| *existing == code) {
            *count += 1;
        } else {
            self.gaps.push((code, 1));
        }
    }
}

pub(super) struct Session {
    tree: Worktree,
    id: String,
    deadline: Instant,
}

impl Session {
    pub(super) fn runtime_id(&self) -> &str {
        &self.id
    }
    pub(super) fn worktree_id(&self) -> &str {
        &self.tree.id
    }
    pub(super) fn call(&self, operation: &str, params: Value) -> Result<Response, Failure> {
        if operation != "verify.sample"
            && !super::mcp::HISTORY.contains(&operation)
            && !super::OPERATIONS.iter().any(|(op, _)| {
                *op == operation
                    && !super::is_production(op)
                    && !op.starts_with("verify.")
                    && *op != "discover"
            })
        {
            return Err(Failure::Invalid);
        }
        self.tree
            .request(self.runtime_id(), self.deadline, operation, params)
            .map_err(|code| Failure::Local(code, Some(self.worktree_id().to_owned())))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn external_deadline_covers_selection_and_all_calls() {
        let args = [
            "--instance=ri_7946ced45017407cabb113734120fced".into(),
            "--json".into(),
        ];
        let parsed = crate::runtime::Arguments::parse("health", &args).unwrap();
        let options = Options::new(&parsed);
        let expires = Instant::now();
        let options = options
            .with_deadline(expires)
            .with_deadline(expires + Duration::from_secs(5));
        assert!(matches!(
            options.pin(),
            Err(Failure::Local(Code::Timeout, None))
        ));
    }

    #[test]
    fn nested_domain_results_and_typed_errors_share_the_same_envelope_checks() {
        for raw in [
            include_str!("../../../tests/fixtures/wire/responses/diagnose.json"),
            include_str!("../../../tests/fixtures/wire/responses/scope_too_broad.json"),
            include_str!("../../../tests/fixtures/wire/responses/unsupported_version.json"),
        ] {
            let reply: Value = serde_json::from_str(raw).unwrap();
            let request = json!({"operation":reply["operation"],"worktree_id":reply["worktree_id"],"runtime_id":reply["runtime_id"]});
            let checked = Response::check(reply.clone(), &request).unwrap();
            assert_eq!(checked.envelope(), &reply);
            if reply["ok"] == false {
                let mut altered = reply;
                altered["error"]["matched"] = json!("private");
                assert!(matches!(
                    Response::check(altered, &request),
                    Err(Code::ProtocolError)
                ));
            }
        }
    }
}
