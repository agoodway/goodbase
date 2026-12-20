use super::shape::{digest, keys, rows, timestamp};
use super::{
    Failure, Invalid, Invocation, Operational, RUN, Reply, Result, SMALL, app, helper, paths, read,
};
use crate::runtime::local::{self, Code, Options, Session};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::{
    collections::HashSet,
    fs::Permissions,
    io::Write,
    os::unix::fs::PermissionsExt,
    path::Path,
    time::{Duration, Instant},
};

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Manifest {
    schema: String,
    workload: Workload,
    samples: Vec<Sample>,
}

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct Workload {
    id: String,
    driver: String,
    fixture: String,
    action: String,
    oracle: String,
    profile: String,
    version: u64,
    root: Root,
    warmups: usize,
    trials: usize,
    concurrency: usize,
}

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct Root {
    view: String,
    event: String,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Sample {
    observation_id: Value,
    outcome: String,
}

impl Manifest {
    fn epoch(&self) -> Option<String> {
        let w = &self.workload;
        let labels = [
            &w.id,
            &w.driver,
            &w.fixture,
            &w.action,
            &w.oracle,
            &w.profile,
            &w.root.view,
            &w.root.event,
        ];
        if self.schema != "gb.runtime.manifest.v1"
            || !(1..=10).contains(&w.trials)
            || w.trials != self.samples.len()
            || w.concurrency != 1
            || w.warmups > 10
            || !(1..=9_007_199_254_740_991).contains(&w.version)
            || !labels.iter().all(|s| {
                (1..=64).contains(&s.len())
                    && s.bytes()
                        .all(|b| b.is_ascii_alphanumeric() || b"_.-".contains(&b))
            })
        {
            return None;
        }
        let mut seen = HashSet::new();
        let mut epoch = None;
        for sample in &self.samples {
            if sample.observation_id.is_null() && sample.outcome == "unknown" {
                continue;
            }
            let id = sample.observation_id.as_str()?;
            let (generation, trial) = id.strip_prefix("obs_")?.split_once('_')?;
            if !matches!(sample.outcome.as_str(), "ok" | "failed" | "unknown")
                || !local::handle(generation, "")
                || !local::handle(trial, "")
                || !seen.insert(id)
                || epoch.is_some_and(|prev| prev != generation)
            {
                return None;
            }
            epoch = Some(generation);
        }
        epoch.map(|s| format!("ep_{s}"))
    }
}

pub(super) fn execute(call: &Invocation<'_>, args: &super::Arguments) -> Result<Reply> {
    let deadline = call.started + Duration::from_millis(args.timeout_ms);
    let options = Options::new(args);
    let paths = paths(args, &["--manifest", "--out"])?;
    let raw = read(paths["--manifest"], SMALL, "invalid_manifest")?;
    let manifest: Manifest = serde_json::from_str(&raw).map_err(|_| Invalid("invalid_manifest"))?;
    let epoch = manifest.epoch().ok_or(Invalid("invalid_manifest"))?;
    let root = options.worktree().map(Path::to_path_buf);
    let session = options.with_deadline(deadline).pin()?;
    let directory = app(root.as_deref())?;
    let mut remaining = 50_000;
    let mut trials = vec![];
    for sample in &manifest.samples {
        if sample.observation_id.is_null() {
            trials.push(Value::Null);
            continue;
        }
        if remaining == 0 {
            return Err(Failure::Local(Code::ScanLimit, Some(session.worktree_id().into())).into());
        }
        let limit = remaining.min(10_000);
        let response = session.call(
            "verify.sample",
            json!({
                "observation_id":sample.observation_id, "epoch":epoch,
                "root":manifest.workload.root, "scan_limit":limit
            }),
        )?;
        let complete = response.envelope()["coverage"]["complete"] == true;
        let mut reply = response.into_reply(|data| {
            projection(data, &session, &sample.observation_id, &epoch, limit)
                && (complete || records_loss(data))
        })?;
        if reply.envelope["ok"] == false {
            reply.envelope["operation"] = json!(call.op);
            reply.envelope["status"] = json!("error");
            reply.envelope["exit_code"] = json!(4);
            reply.envelope["error"]["field"] = Value::Null;
            reply.human = reply.envelope["error"]["message"]
                .as_str()
                .ok_or(Failure::Internal)?
                .into();
            return Ok(reply);
        }
        let data = &reply.envelope["data"];
        remaining -= data["examined"].as_u64().ok_or(Failure::Internal)?;
        trials.push(Value::String(data.to_string()));
    }
    let run = helper::invoke(
        &directory,
        json!({"mode":"freeze","manifest":raw,"trials":trials}),
        deadline,
    )?;
    let bytes = run.to_string();
    if bytes.len() > RUN {
        return Err(Operational("output_limit"));
    }
    let summary = summary(&run, &manifest, &session, bytes.len()).ok_or(Failure::Internal)?;
    let reply = call.success(summary, Some((session.worktree_id(), session.runtime_id())))?;
    publish(Path::new(paths["--out"]), bytes.as_bytes(), deadline)?;
    Ok(reply)
}

fn records_loss(data: &Value) -> bool {
    data["environment"].is_null()
        || data["build_id"].is_null()
        || data["metrics"].as_object().is_some_and(|metrics| {
            metrics
                .values()
                .any(|fact| fact["gaps"].as_array().is_some_and(|gaps| !gaps.is_empty()))
        })
}

fn projection(
    data: &Value,
    session: &Session,
    observation: &Value,
    epoch: &str,
    limit: u64,
) -> bool {
    keys(
        data,
        "runtime_id epoch observation_id revision root_id root_event_id worktree_id process_id view_id emitter_id span_id started_at ended_at repos metrics environment build_id examined",
    ) && data["runtime_id"] == session.runtime_id()
        && data["worktree_id"] == session.worktree_id()
        && data["epoch"] == epoch
        && data["observation_id"] == *observation
        && data["examined"].as_u64().is_some_and(|n| n <= limit)
        && data["repos"].is_array()
        && metrics(&data["metrics"], true)
        && environment(&data["environment"])
        && ["started_at", "ended_at"]
            .iter()
            .all(|key| data[key].is_null() || timestamp(&data[key]))
        && (data["build_id"].is_null() || data["build_id"].is_string())
        && [
            ("revision", "rev_"),
            ("root_id", "root_"),
            ("root_event_id", "ev_"),
            ("process_id", "pr_"),
            ("view_id", "lv_"),
            ("emitter_id", "em_"),
            ("span_id", "sp_"),
        ]
        .iter()
        .all(|(key, prefix)| {
            data[key].is_null() || data[key].as_str().is_some_and(|s| local::handle(s, prefix))
        })
}

fn environment(env: &Value) -> bool {
    env.is_null()
        || (keys(env, "environment otp elixir db_profile capture")
            && keys(&env["capture"], "scope trace equality repos"))
}

fn metrics(value: &Value, projection: bool) -> bool {
    keys(
        value,
        "observation.roots observation.exceptions live_view.handler db.queries db.total db.repeat",
    ) && value.as_object().is_some_and(|facts| {
        facts.values().all(|fact| {
            let shape = if projection {
                keys(
                    fact,
                    "value unit semantics refs omitted_refs population samples gaps",
                ) && rows(&fact["gaps"], "code lost")
            } else {
                keys(fact, "value unit semantics refs omitted_refs")
            };
            shape && rows(&fact["refs"], "kind id")
        })
    })
}

fn summary(run: &Value, manifest: &Manifest, session: &Session, bytes: usize) -> Option<Value> {
    let samples = run["samples"].as_array()?;
    if !keys(
        run,
        "schema runtime_id workload environment build_id run_id samples frozen_at",
    ) || run["schema"] != "gb.runtime.run.v1"
        || run["runtime_id"] != session.runtime_id()
        || run["workload"] != json!(manifest.workload)
        || !timestamp(&run["frozen_at"])
        || !digest(&run["run_id"], "run_")
        || !environment(&run["environment"])
        || samples.len() != manifest.samples.len()
    {
        return None;
    }
    let mut gaps = Vec::new();
    for (sample, expected) in samples.iter().zip(&manifest.samples) {
        if sample["observation_id"] != expected.observation_id
            || sample["outcome"] != expected.outcome
            || !keys(
                sample,
                "observation_id outcome revision started_at ended_at root_id root_event_id metrics gaps",
            )
            || !metrics(&sample["metrics"], false)
            || !rows(&sample["gaps"], "trial code affects lost")
        {
            return None;
        }
        gaps.extend(sample["gaps"].as_array()?.iter());
    }
    let omitted = gaps.len().saturating_sub(32);
    gaps.truncate(32);
    Some(
        json!({"status":"frozen","exit_code":0,"run_id":run["run_id"],"frozen_at":run["frozen_at"],
        "sample_count":samples.len(),"gaps":gaps,"omitted_gaps":omitted,"bytes_written":bytes}),
    )
}

fn publish(path: &Path, bytes: &[u8], deadline: Instant) -> Result<()> {
    let failed = |_| Operational("write_failed");
    let mut file =
        tempfile::NamedTempFile::new_in(path.parent().ok_or(Operational("write_failed"))?)
            .map_err(failed)?;
    file.as_file()
        .set_permissions(Permissions::from_mode(0o600))
        .map_err(failed)?;
    file.write_all(bytes).map_err(failed)?;
    file.as_file().sync_all().map_err(failed)?;
    if Instant::now() >= deadline {
        return Err(Operational("timeout"));
    }
    file.persist_noclobber(path)
        .map_err(|_| Operational("write_failed"))?;
    Ok(())
}
