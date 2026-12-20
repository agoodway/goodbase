mod confidence;
#[cfg(all(target_os = "linux", feature = "runtime-local"))]
mod freeze;
mod helper;
mod shape;

use super::{Arguments, Failure, Reply};
use chrono::{DateTime, SecondsFormat, Utc};
use serde_json::{Value, json};
use std::{
    collections::HashMap,
    fmt::Write,
    fs::File,
    io::Read,
    path::{Path, PathBuf},
    time::{Duration, Instant, SystemTime},
};

pub(super) const HANDLER: Option<super::Handler> = Some(run);

const SMALL: usize = 16 * 1024;
const RUN: usize = 256 * 1024;
const DISPLAY: usize = 64 * 1024;

enum Error {
    Launcher(Failure),
    Invalid(&'static str),
    Operational(&'static str),
}

impl From<Failure> for Error {
    fn from(value: Failure) -> Self {
        Self::Launcher(value)
    }
}

use Error::{Invalid, Operational};
type Result<T> = std::result::Result<T, Error>;

struct Invocation<'a> {
    op: &'a str,
    started: Instant,
    captured: SystemTime,
    deadline: Instant,
}

fn run(op: &str, args: &[String]) -> std::result::Result<Reply, Failure> {
    let started = Instant::now();
    let call = Invocation {
        op,
        started,
        captured: SystemTime::now(),
        deadline: started + Duration::from_secs(5),
    };
    let args = Arguments::parse(op, args)?;
    match call.execute(&args) {
        Ok(reply) => Ok(reply),
        Err(error) => {
            let (code, failure) = match error {
                Invalid(code) => (code, Failure::Invalid),
                Operational(code) => (code, Failure::Internal),
                Error::Launcher(failure) => return Err(failure),
            };
            let (mut reply, _) = super::failure(op, true, failure, started, call.captured);
            let message = match code {
                "invalid_policy" => "Check the verification policy.",
                "invalid_run" => "Check the verification run and its digest.",
                "invalid_manifest" => "Check the workload manifest and observation IDs.",
                "read_failed" => "Cannot read the verification file.",
                "write_failed" => "Cannot publish the run. Choose a new writable destination.",
                "timeout" => "Runtime deadline expired.",
                "output_limit" => "The verification result exceeds the output limit.",
                "evaluator_unavailable" => {
                    "Run from a trusted checkout with the verification task compiled."
                }
                "invalid_trial" => "Invalid verification trial.",
                _ => "Invalid verification result.",
            };
            reply.envelope["error"] =
                json!({"code":code,"message":message,"field":null,"retryable":code=="timeout"});
            reply.human = message.into();
            Ok(reply)
        }
    }
}

impl Invocation<'_> {
    fn execute(&self, args: &Arguments) -> Result<Reply> {
        let (mode, flags): (_, &[_]) = match self.op {
            "verify.assert" => ("assert", &["--run", "--policy"]),
            "verify.compare" => ("compare", &["--baseline", "--candidate", "--policy"]),
            #[cfg(all(target_os = "linux", feature = "runtime-local"))]
            "verify.freeze" => return freeze::execute(self, args),
            _ => return Err(Failure::Disabled.into()),
        };
        let paths = paths(args, flags)?;
        let mut request = json!({"mode":mode});
        for &flag in flags {
            let (limit, code) = if flag == "--policy" {
                (SMALL, "invalid_policy")
            } else {
                (RUN, "invalid_run")
            };
            request[&flag[2..]] = json!(read(paths[flag], limit, code)?);
        }
        let mut report = helper::invoke(&app(None)?, request, self.deadline)?;
        if !shape::report(&report, mode) {
            return Err(Failure::Internal.into());
        }
        if mode == "compare" {
            confidence::apply(&mut report)?;
        }
        self.success(report, None)
    }

    fn success(&self, data: Value, target: Option<(&str, &str)>) -> Result<Reply> {
        let mut envelope = json!({
            "version":1,"operation":self.op,"ok":true,
            "worktree_id":target.map(|t| t.0),"runtime_id":target.map(|t| t.1),
            "captured_at":DateTime::<Utc>::from(self.captured).to_rfc3339_opts(SecondsFormat::Millis,true),
            "duration_ms":self.started.elapsed().as_millis(),"redaction":"summary_v1","error":null,
            "coverage":{"scope":if target.is_some() {"local_node"} else {"offline"},
                "complete":true,"truncated":false,"gaps":[]},
            "data":data
        });
        let omitted = envelope["data"]["omitted_gaps"]
            .as_u64()
            .ok_or(Failure::Internal)?;
        if omitted > 0 {
            envelope["coverage"]["complete"] = json!(false);
            envelope["coverage"]["truncated"] = json!(true);
            envelope["coverage"]["gaps"] =
                json!([{"section":"metrics","code":"row_limit","count":omitted}]);
        }
        if envelope.to_string().len() >= DISPLAY {
            if let Some(rows) = envelope["data"]["checks"].as_array_mut() {
                for row in rows {
                    let omitted = row["omitted_refs"].as_u64().ok_or(Failure::Internal)?;
                    let count = row["refs"].as_array().ok_or(Failure::Internal)?.len();
                    row["omitted_refs"] =
                        json!(omitted.checked_add(count as u64).ok_or(Failure::Internal)?);
                    row["refs"] = json!([]);
                }
            }
            if envelope.to_string().len() >= DISPLAY {
                return Err(Operational("output_limit"));
            }
        }
        let data = &envelope["data"];
        let mut human = format!(
            "{}  {}  {}  {}\n",
            self.op,
            target.map_or("offline", |t| t.1),
            envelope["captured_at"],
            data["status"].as_str().unwrap_or_default()
        );
        for (key, value) in data.as_object().ok_or(Failure::Internal)? {
            if let Some(rows) = value.as_array() {
                for row in rows {
                    let _ = writeln!(human, "{key}  {row}");
                }
            } else {
                let _ = writeln!(human, "{key}  {value}");
            }
        }
        if human.len() > DISPLAY {
            return Err(Operational("output_limit"));
        }
        Ok(Reply { envelope, human })
    }
}

fn paths<'a>(args: &Arguments<'a>, flags: &[&str]) -> Result<HashMap<&'a str, &'a str>> {
    let mut paths = HashMap::new();
    for &(key, value) in &args.flags {
        if !flags.contains(&key) || value.starts_with('-') {
            return Err(Failure::Invalid.into());
        }
        paths.insert(key, value);
    }
    if paths.len() != flags.len() {
        return Err(Failure::Invalid.into());
    }
    Ok(paths)
}

fn app(root: Option<&Path>) -> Result<PathBuf> {
    let umbrella = |root: &Path| {
        let dir = root.join("app");
        (dir.join("mix.exs").is_file() && dir.join("umbrella_apps.exs").is_file()).then_some(dir)
    };
    match root {
        Some(path) => umbrella(path),
        None => std::env::current_dir()
            .ok()
            .and_then(|cwd| cwd.ancestors().find_map(umbrella)),
    }
    .ok_or(Operational("evaluator_unavailable"))
}

fn read(path: &str, limit: usize, code: &'static str) -> Result<String> {
    if !Path::new(path).is_file() {
        return Err(Operational("read_failed"));
    }
    let mut bytes = Vec::new();
    File::open(path)
        .and_then(|f| f.take(limit as u64 + 1).read_to_end(&mut bytes))
        .map_err(|_| Operational("read_failed"))?;
    if bytes.len() > limit {
        return Err(Invalid(code));
    }
    String::from_utf8(bytes).map_err(|_| Invalid(code))
}
