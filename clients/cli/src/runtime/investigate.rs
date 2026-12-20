use super::{Arguments, Failure, Reply, local::umbrella};
use chrono::{DateTime, SecondsFormat, Utc};
use serde_json::{Value, json};
use std::{
    collections::HashMap,
    fs::File,
    io::Read,
    path::Path,
    process::{Command, Stdio},
    time::{Instant, SystemTime},
};

const DRIVER: &str = "apps/goodbase_runtime/test/acceptance/browser.sh";
const LIMIT: u64 = 1024 * 1024;

pub(super) fn run(op: &str, argv: &[String]) -> Result<Reply, Failure> {
    let started = Instant::now();
    let captured = SystemTime::now();
    let args = Arguments::parse(op, argv)?;
    let flags: HashMap<_, _> = args.flags.into_iter().collect();
    let workload = *flags.get("--workload").ok_or(Failure::Invalid)?;
    let out = Path::new(flags.get("--out").ok_or(Failure::Invalid)?);
    let replay = flags.contains_key("--patch");
    if flags.values().any(|v| v.starts_with('-'))
        || !replay && (flags.contains_key("--applied") || flags.contains_key("--policy"))
        || out.symlink_metadata().is_ok()
        || ["--patch", "--policy"]
            .iter()
            .any(|k| flags.get(k).is_some_and(|v| !Path::new(v).is_file()))
    {
        return Err(Failure::Invalid);
    }

    let app = umbrella(args.worktree.map(Path::new))?;
    let code = invoke(&app, &flags, out, workload, replay)?;
    let mut data = read_result(out)?;
    let verdict = data["status"].as_str().ok_or(Failure::Internal)?;
    let gaps = data["gaps"].as_array().ok_or(Failure::Internal)?.len();
    if data["workload"] != workload
        || !matches!(verdict, "pass" | "fail" | "inconclusive")
        || !data["checks"].is_array()
        || data["diagnosis"].is_null()
        || data["outcomes"].is_null()
        || (verdict == "pass"
            && (gaps != 0 || !data["before"].is_object() || (replay && !data["after"].is_object())))
        || data.get("exit_code").is_some_and(|v| v != &json!(code))
    {
        return Err(Failure::Internal);
    }
    let human = format!(
        "investigate  {workload}  {verdict}\n{}\n",
        out.join("result.json").display()
    );
    let complete = gaps == 0 && verdict != "inconclusive";
    data["exit_code"] = json!(code);
    let envelope = json!({
        "version": 1, "operation": op, "ok": true,
        "worktree_id": null, "runtime_id": null,
        "captured_at": DateTime::<Utc>::from(captured).to_rfc3339_opts(SecondsFormat::Millis, true),
        "duration_ms": started.elapsed().as_millis(),
        "coverage": {"scope":"worktree", "complete":complete, "truncated":false,
            "gaps": if complete { json!([]) } else { json!([{"section":"investigation","code":"incomplete","count":gaps.max(1)}]) }},
        "redaction": "summary_v1", "data": data, "error": null
    });
    Ok(Reply { envelope, human })
}

fn invoke(
    app: &Path,
    flags: &HashMap<&str, &str>,
    out: &Path,
    workload: &str,
    replay: bool,
) -> Result<i32, Failure> {
    let mut driver = Command::new(app.join(DRIVER));
    driver
        .arg(if replay { "replay" } else { "capture" })
        .args(["--workload", workload]);
    for key in ["--patch", "--policy"] {
        if let Some(path) = flags.get(key) {
            driver.arg(key).arg(path);
        }
    }
    if flags.contains_key("--applied") {
        driver.arg("--applied");
    }
    let status = driver
        .arg(out)
        .env_remove("GB_DELAY")
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .status()
        .map_err(|_| Failure::Internal)?;
    match status.code() {
        Some(2) => Err(Failure::Invalid),
        Some(code @ (0 | 1 | 3)) => Ok(code),
        _ => Err(Failure::Internal),
    }
}

fn read_result(out: &Path) -> Result<Value, Failure> {
    // Only the private artifact carries the verdict. A build may itself exit 1.
    let result = out.join("result.json");
    if !result.is_file() {
        return Err(Failure::Internal);
    }
    let mut bytes = Vec::new();
    File::open(result)
        .and_then(|f| f.take(LIMIT + 1).read_to_end(&mut bytes))
        .map_err(|_| Failure::Internal)?;
    if bytes.len() as u64 > LIMIT {
        return Err(Failure::Internal);
    }
    serde_json::from_slice(&bytes).map_err(|_| Failure::Internal)
}
