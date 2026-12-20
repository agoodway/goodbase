#![cfg(unix)]
mod common;

use serde_json::{Value, json};
use std::{
    fs::{self, Permissions},
    os::unix::fs::PermissionsExt,
    path::{Path, PathBuf},
    process::{Command, Output},
};
use tempfile::TempDir;

const FACTS: &str = "../../app/apps/goodbase_runtime/test/fixtures/facts";
const ASSERT: &[&str] = &["assert", "--run", "run file", "--policy=policy"];

fn fixture(name: &str) -> Value {
    serde_json::from_slice(
        &fs::read(format!("tests/fixtures/runtime_verify/save.{name}.json")).unwrap(),
    )
    .unwrap()
}

struct Checkout(TempDir);

impl Checkout {
    fn new() -> Self {
        let tmp = tempfile::tempdir().unwrap();
        let root = tmp.path();
        fs::create_dir(root.join("app")).unwrap();
        for path in ["app/mix.exs", "app/umbrella_apps.exs", "run file", "policy"] {
            fs::write(root.join(path), format!("input for {path}\n")).unwrap();
        }
        Self(tmp)
    }
    fn path(&self, file: &str) -> PathBuf {
        self.0.path().join(file)
    }
    fn helper(&self, script: &str) {
        let path = self.path("mix");
        fs::write(&path,format!("#!/bin/sh\nset -eu\ntest \"$#\" = 1 && test \"$1\" = goodbase.runtime.verify || exit 1\ntest -f umbrella_apps.exs\necho private >&2\n{script}\n")).unwrap();
        fs::set_permissions(path, Permissions::from_mode(0o700)).unwrap();
    }
    fn answer(&self, reply: Value) {
        self.helper("/bin/cat > request\n/bin/cat response");
        fs::write(self.path("app/response"), format!("{reply}\n")).unwrap();
    }
    fn cli(&self, args: &[&str]) -> Output {
        Command::new(common::stock_binary())
            .current_dir(self.0.path())
            .env_clear()
            .env("PATH", self.0.path())
            .env(common::var("URL"), "private")
            .args(["runtime", "verify"])
            .args(args)
            .output()
            .unwrap()
    }
    fn json(&self, args: &[&str], exit: i32) -> Value {
        output(self.cli(&[args, &["--json"]].concat()), exit)
    }
}

fn output(out: Output, exit: i32) -> Value {
    assert!(out.stderr.is_empty(), "{out:?}");
    assert_eq!(out.status.code(), Some(exit), "{out:?}");
    assert!(out.stdout.len() <= 65536);
    let raw = String::from_utf8(out.stdout).unwrap();
    assert!(raw.ends_with('\n') && raw.lines().count() == 1 && !raw.contains("private"));
    let result: Value = serde_json::from_str(&raw).unwrap();
    assert_eq!(result["ok"], matches!(exit, 0 | 1 | 3));
    let verdict = if result["ok"] == true {
        &result["data"]
    } else {
        &result
    };
    assert_eq!(verdict["exit_code"], exit);
    result
}

#[test]
fn offline_preserves_input_text_and_completed_verdicts() {
    let tree = Checkout::new();
    let mut data = fixture("report");
    for (status, exit) in [("pass", 0), ("fail", 1), ("inconclusive", 3)] {
        data["status"] = json!(status);
        data["exit_code"] = json!(exit);
        data["checks"][0]["status"] = json!(status);
        tree.answer(json!({"ok":true,"data":data}));
        let reply = tree.json(ASSERT, exit);
        assert_eq!(reply["coverage"]["scope"], "offline");
        assert!(reply["worktree_id"].is_null() && reply["runtime_id"].is_null());
        assert_eq!(reply["data"], data);
        let human = tree.cli(ASSERT);
        assert_eq!(human.status.code(), Some(exit));
        assert!(human.stderr.is_empty());
        let human = String::from_utf8(human.stdout).unwrap();
        assert!(human.contains(status) && human.contains(&data["candidate"].to_string()));
        for check in data["checks"].as_array().unwrap() {
            assert!(human.contains(&check.to_string()));
        }
    }
    let request: Value =
        serde_json::from_slice(&fs::read(tree.path("app/request")).unwrap()).unwrap();
    assert_eq!(
        request,
        json!({"mode":"assert","run":"input for run file\n","policy":"input for policy\n"})
    );
    tree.answer(
        json!({"ok":false,"schema":"gb.runtime.error.v1","status":"invalid","exit_code":2,
        "error":{"code":"invalid_policy","field":"private","retryable":false}}),
    );
    assert_eq!(tree.json(ASSERT, 2)["error"]["code"], "invalid_policy");
}

#[test]
fn missing_malformed_and_noisy_helpers_fail_closed() {
    let tree = Checkout::new();
    assert_eq!(
        tree.json(ASSERT, 4)["error"]["code"],
        "evaluator_unavailable"
    );
    for script in [
        "echo private; exit 1",
        "echo private",
        "echo '{}'; echo '{}'",
        "/bin/cat >/dev/null; /usr/bin/head -c 65537 /dev/zero",
    ] {
        tree.helper(script);
        tree.json(ASSERT, 4);
    }
    let mut data = fixture("report");
    data["checks"][0]["sql"] = json!("private");
    tree.answer(json!({"ok":true,"data":data}));
    tree.json(ASSERT, 4);
    let mut data = fixture("report");
    data["exit_code"] = json!(3);
    tree.answer(json!({"ok":true,"data":data}));
    tree.json(ASSERT, 4);
}

#[test]
fn bad_options_and_file_limits_precede_helper_launch() {
    let tree = Checkout::new();
    tree.answer(json!({}));
    for extra in [
        "--target=local",
        "--instance=private",
        "--baseline=private",
        "--run=private",
        "private",
    ] {
        tree.json(&[ASSERT, &[extra]].concat(), 2);
    }
    tree.json(
        &["compare", "--candidate", "missing", "--policy", "policy"],
        2,
    );
    assert_eq!(
        tree.json(&["assert", "--run=private", "--policy=policy"], 4)["error"]["code"],
        "read_failed"
    );
    fs::write(tree.path("policy"), vec![b' '; 16385]).unwrap();
    assert_eq!(tree.json(ASSERT, 2)["error"]["code"], "invalid_policy");
    fs::write(tree.path("run file"), vec![b' '; 262145]).unwrap();
    assert_eq!(tree.json(ASSERT, 2)["error"]["code"], "invalid_run");
    assert!(!tree.path("app/request").exists());
}

#[test]
fn copies_match_runtime_fixtures_when_installed() {
    if !Path::new(FACTS).exists() {
        return;
    }
    for name in ["manifest", "facts", "run", "report"] {
        assert_eq!(
            fixture(name),
            serde_json::from_slice::<Value>(
                &fs::read(format!("{FACTS}/save.{name}.json")).unwrap()
            )
            .unwrap()
        );
    }
}

#[test]
#[ignore = "requires the precompiled Runtime Mix task in the test environment"]
fn real_offline_reports_match_evaluator_fixtures() {
    let run = |args: &[&str], exit| {
        output(
            Command::new(common::stock_binary())
                .current_dir(FACTS)
                .env("MIX_ENV", "test")
                .env("ERL_FLAGS", "+S 4:4")
                .args(["runtime", "verify"])
                .args(args)
                .arg("--json")
                .output()
                .unwrap(),
            exit,
        )
    };
    for (name, exit) in [("save", 0), ("failed_with_loss", 1), ("compare", 3)] {
        let file = format!("{name}.run.json");
        let args: &[&str] = if name == "compare" {
            &[
                "compare",
                "--baseline",
                "save.run.json",
                "--candidate",
                "candidate.run.json",
                "--policy",
                "compare.policy.json",
            ]
        } else {
            &["assert", "--run", &file, "--policy", "save.policy.json"]
        };
        let mut data = run(args, exit)["data"].take();
        let mut expected: Value =
            serde_json::from_slice(&fs::read(format!("{FACTS}/{name}.report.json")).unwrap())
                .unwrap();
        if name == "compare" {
            expected["status"] = json!("inconclusive");
            expected["exit_code"] = json!(3);
            expected["checks"][0]["status"] = json!("inconclusive");
            expected["checks"][0]["reasons"] = json!(["insufficient_trials"]);
            expected["checks"][0]["confidence"] =
                json!({"additional_trials":2,"rationale":"insufficient_trials"});
        }
        data["evaluated_at"] = expected["evaluated_at"].clone();
        assert_eq!(data, expected);
    }
    assert_eq!(
        run(
            &[
                "assert",
                "--run",
                "save.run.json",
                "--policy",
                "invalid/unknown_metric.policy.json"
            ],
            2
        )["error"]["code"],
        "invalid_policy"
    );
}

#[cfg(not(all(target_os = "linux", feature = "runtime-local")))]
#[test]
fn freeze_requires_local_transport() {
    let tree = Checkout::new();
    assert_eq!(
        tree.json(&["freeze", "--manifest=m", "--out=r"], 4)["error"]["code"],
        "disabled"
    );
}

#[cfg(all(target_os = "linux", feature = "runtime-local"))]
mod freeze {
    use super::*;
    use rustix::process::geteuid;
    use sha2::{Digest, Sha256};
    use std::{
        fs::DirBuilder,
        io::{ErrorKind, Read, Write},
        os::unix::{
            ffi::OsStrExt,
            fs::{DirBuilderExt, MetadataExt, symlink},
            net::UnixListener,
        },
        thread,
        time::{Duration, Instant},
    };
    const ID: &str = "ri_7946ced45017407cabb113734120fced";
    const FREEZE: &[&str] = &[
        "freeze",
        "--target=local",
        "--instance",
        ID,
        "--manifest",
        "manifest",
        "--out",
        "run",
    ];

    struct Server {
        dir: PathBuf,
        listener: UnixListener,
        tree: String,
    }
    impl Drop for Server {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.dir);
        }
    }
    impl Server {
        fn new(checkout: &Checkout) -> Self {
            let digest = format!(
                "{:x}",
                Sha256::digest(
                    checkout
                        .path("app")
                        .canonicalize()
                        .unwrap()
                        .as_os_str()
                        .as_bytes()
                )
            );
            let uid = geteuid().as_raw();
            let base = PathBuf::from(format!("/tmp/gbr-{uid}"));
            if let Err(e) = DirBuilder::new().mode(0o700).create(&base) {
                assert_eq!(e.kind(), ErrorKind::AlreadyExists);
            }
            let meta = fs::symlink_metadata(&base).unwrap();
            assert!(meta.is_dir() && meta.uid() == uid && meta.mode() & 0o7777 == 0o700);
            let dir = base.join(&digest[..24]);
            DirBuilder::new().mode(0o700).create(&dir).unwrap();
            let path = dir.join(format!("{}.sock", &ID[3..]));
            let listener = UnixListener::bind(&path).unwrap();
            fs::set_permissions(path, Permissions::from_mode(0o600)).unwrap();
            listener.set_nonblocking(true).unwrap();
            Self {
                dir,
                listener,
                tree: format!("wt_{digest}"),
            }
        }
        fn sample(&self) -> Value {
            let mut response: Value =
                serde_json::from_str(include_str!("fixtures/wire/responses/hello.json")).unwrap();
            response["worktree_id"] = json!(self.tree);
            response["operation"] = json!("verify.sample");
            let mut facts = fixture("facts");
            facts["worktree_id"] = json!(self.tree);
            facts["examined"] = json!(6);
            let run = fixture("run");
            for key in ["environment", "build_id"] {
                facts[key] = run[key].clone();
            }
            response["data"] = facts;
            response
        }
        fn serve(self, replies: Vec<Value>) -> thread::JoinHandle<()> {
            thread::spawn(move || {
                let start = Instant::now();
                let mut remaining = 50000;
                for (index, reply) in replies.into_iter().enumerate() {
                    let mut stream = loop {
                        match self.listener.accept() {
                            Ok((stream, _)) => break stream,
                            Err(e)
                                if e.kind() == ErrorKind::WouldBlock
                                    && start.elapsed() < Duration::from_secs(5) =>
                            {
                                thread::sleep(Duration::from_millis(1))
                            }
                            Err(e) => panic!("{e}"),
                        }
                    };
                    stream
                        .set_read_timeout(Some(Duration::from_secs(2)))
                        .unwrap();
                    let mut header = [0u8; 4];
                    stream.read_exact(&mut header).unwrap();
                    let n = u32::from_be_bytes(header);
                    assert!((1..=4096).contains(&n));
                    let mut body = vec![0; n as usize];
                    stream.read_exact(&mut body).unwrap();
                    let request: Value = serde_json::from_slice(&body).unwrap();
                    assert_eq!(request["runtime_id"], ID);
                    assert_eq!(request["worktree_id"], self.tree);
                    assert_eq!(request["operation"], "verify.sample");
                    assert!((1..=1000).contains(&request["budget_ms"].as_u64().unwrap()));
                    assert_eq!(
                        request["params"],
                        json!({"epoch":fixture("facts")["epoch"],"observation_id":obs(index+1),
                        "root":fixture("manifest")["workload"]["root"],"scan_limit":remaining.min(10000)})
                    );
                    remaining -= reply["data"]["examined"].as_u64().unwrap_or_default();
                    let bytes = reply.to_string();
                    assert!(bytes.len() <= 65536);
                    stream
                        .write_all(&(bytes.len() as u32).to_be_bytes())
                        .unwrap();
                    stream.write_all(bytes.as_bytes()).unwrap();
                }
            })
        }
    }
    fn obs(n: usize) -> String {
        format!("obs_{:032x}_{n:032x}", 1)
    }
    fn plan(tree: &Checkout, n: usize) {
        let mut manifest = fixture("manifest");
        manifest["workload"]["trials"] = json!(n);
        manifest["samples"] = json!(
            (1..=n)
                .map(|i| json!({"observation_id":obs(i),"outcome":"ok"}))
                .collect::<Vec<_>>()
        );
        fs::write(
            tree.path("manifest"),
            format!("{manifest}{}", " ".repeat(4096)),
        )
        .unwrap();
    }
    fn freeze(tree: &Checkout, args: &[&str], exit: i32) -> Value {
        let server = Server::new(tree);
        let reply = server.sample();
        let task = server.serve(vec![reply]);
        let result = tree.json(args, exit);
        task.join().unwrap();
        result
    }
    #[test]
    fn publishes_only_after_assembly_and_never_replaces_a_destination() {
        let tree = Checkout::new();
        plan(&tree, 1);
        let run = fixture("run");
        tree.answer(json!({"ok":true,"data":run}));
        let reply = freeze(&tree, FREEZE, 0);
        let path = tree.path("run");
        assert_eq!(fs::metadata(&path).unwrap().mode() & 0o777, 0o600);
        let bytes = fs::read(&path).unwrap();
        assert_eq!(serde_json::from_slice::<Value>(&bytes).unwrap(), run);
        assert_eq!(reply["data"]["status"], "frozen");
        assert_eq!(reply["data"]["bytes_written"], bytes.len());
        let request: Value =
            serde_json::from_slice(&fs::read(tree.path("app/request")).unwrap()).unwrap();
        assert_eq!(request["mode"], "freeze");
        assert_eq!(
            request["manifest"],
            fs::read_to_string(tree.path("manifest")).unwrap()
        );
        let sample: Value = serde_json::from_str(request["trials"][0].as_str().unwrap()).unwrap();
        assert_eq!(sample["examined"], 6);
        assert_eq!(sample["worktree_id"], reply["worktree_id"]);
        fs::write(&path, "original").unwrap();
        let count = fs::read_dir(tree.0.path()).unwrap().count();
        assert_eq!(freeze(&tree, FREEZE, 4)["error"]["code"], "write_failed");
        assert_eq!(fs::read_to_string(&path).unwrap(), "original");
        fs::remove_file(&path).unwrap();
        symlink(tree.path("missing"), &path).unwrap();
        assert_eq!(freeze(&tree, FREEZE, 4)["error"]["code"], "write_failed");
        assert!(!tree.path("missing").exists() && path.is_symlink());
        assert_eq!(fs::read_dir(tree.0.path()).unwrap().count(), count);
    }

    #[test]
    fn invalid_manifest_mismatched_projection_and_access_denial_do_not_reach_helper() {
        let tree = Checkout::new();
        tree.answer(json!({"ok":true,"data":fixture("run")}));
        plan(&tree, 2);
        let raw = fs::read_to_string(tree.path("manifest")).unwrap();
        for bad in [
            raw.replace(&obs(2), &obs(1)),
            raw.replace(&obs(2), &format!("obs_{:032x}_{:032x}", 2, 2)),
            raw.replace("\"save\"", "\"private sql\""),
            raw.replace("\"trials\":2", "\"trials\":2,\"trials\":2"),
        ] {
            fs::write(tree.path("manifest"), bad).unwrap();
            assert_eq!(tree.json(FREEZE, 2)["error"]["code"], "invalid_manifest");
        }
        plan(&tree, 1);
        for (key, bad) in [
            ("epoch", json!(format!("ep_{:032x}", 2))),
            ("runtime_id", json!("private")),
            ("worktree_id", json!("private")),
            ("observation_id", json!(obs(2))),
            ("examined", json!(10001)),
            ("sql", json!("private")),
        ] {
            let server = Server::new(&tree);
            let mut reply = server.sample();
            reply["data"][key] = bad;
            let task = server.serve(vec![reply]);
            assert_eq!(tree.json(FREEZE, 4)["error"]["code"], "protocol_error");
            task.join().unwrap();
        }
        let server = Server::new(&tree);
        let mut partial = server.sample();
        partial["coverage"] = json!({"scope":"local_node","complete":false,"truncated":true,
            "gaps":[{"section":"metrics","code":"scan_limit","count":null}]});
        let task = server.serve(vec![partial]);
        assert_eq!(tree.json(FREEZE, 4)["error"]["code"], "protocol_error");
        task.join().unwrap();
        let server = Server::new(&tree);
        let mut denied = server.sample();
        denied["ok"] = json!(false);
        denied["coverage"]["complete"] = json!(false);
        denied["data"] = Value::Null;
        denied["error"] =
            json!({"code":"access_denied","message":"Access denied.","retryable":false});
        let task = server.serve(vec![denied]);
        let result = tree.json(FREEZE, 4);
        task.join().unwrap();
        assert_eq!(result["operation"], "verify.freeze");
        assert_eq!(result["error"]["code"], "access_denied");
        assert!(!tree.path("app/request").exists() && !tree.path("run").exists());
    }

    #[test]
    fn stops_on_restart_scan_exhaustion_and_helper_deadline() {
        let tree = Checkout::new();
        plan(&tree, 2);
        freeze(&tree, FREEZE, 4);
        plan(&tree, 7);
        let server = Server::new(&tree);
        let replies = (1..=6)
            .map(|n| {
                let mut r = server.sample();
                r["data"]["observation_id"] = json!(obs(n));
                r["data"]["examined"] = json!(match n {
                    5 => 9999,
                    6 => 1,
                    _ => 10000,
                });
                r
            })
            .collect();
        let task = server.serve(replies);
        assert_eq!(tree.json(FREEZE, 4)["error"]["code"], "scan_limit");
        task.join().unwrap();
        plan(&tree, 1);
        tree.helper("exec /bin/sleep 10");
        assert_eq!(
            freeze(&tree, &[FREEZE, &["--timeout-ms=250"]].concat(), 4)["error"]["code"],
            "timeout"
        );
        assert!(!tree.path("run").exists());
    }

    #[test]
    #[ignore = "requires the precompiled Runtime Mix task in the test environment"]
    fn real_assembly_of_a_large_run_then_offline_assert_without_the_socket() {
        let tree = Checkout::new();
        let libs = Path::new("../../app/_build/test/lib")
            .canonicalize()
            .unwrap();
        fs::write(tree.path("app/mix.exs"), "").unwrap();
        plan(&tree, 10);
        let server = Server::new(&tree);
        let replies = (1..=10)
            .map(|n| {
                let mut r = server.sample();
                let data = &mut r["data"];
                data["observation_id"] = json!(obs(n));
                data["revision"] = json!(format!("rev_{n:032x}"));
                data["started_at"] = json!(format!("2026-12-13T15:00:{n:02}.000000Z"));
                data["ended_at"] = json!(format!("2026-12-13T15:00:{n:02}.180000Z"));
                data["root_id"] = Value::Null;
                data["root_event_id"] = Value::Null;
                for (i, fact) in data["metrics"]
                    .as_object_mut()
                    .unwrap()
                    .values_mut()
                    .enumerate()
                {
                    fact["value"] = Value::Null;
                    fact["refs"] = json!([]);
                    fact["gaps"] = json!(
                        [
                            "unknown_coverage",
                            "dropped",
                            "sampled",
                            "evicted",
                            "truncated",
                            "capture_disabled",
                            "scan_limit",
                            "untracked_child",
                            "ambiguous_attribution",
                            "missing_start",
                            "missing_duration",
                            "no_unique_root",
                            "expired",
                            "unpinned_revision",
                            "missing_stop"
                        ]
                        .iter()
                        .map(|code| json!({"code":code,"lost":i+1}))
                        .collect::<Vec<_>>()
                    );
                }
                r
            })
            .collect();
        let task = server.serve(replies);
        let run = |args: &[&str], exit| {
            output(
                Command::new(common::stock_binary())
                    .current_dir(tree.0.path())
                    .env("ERL_LIBS", &libs)
                    .env("MIX_ENV", "test")
                    .env("ERL_FLAGS", "+S 4:4")
                    .args(["runtime", "verify"])
                    .args(args)
                    .arg("--json")
                    .output()
                    .unwrap(),
                exit,
            )
        };
        let frozen = run(FREEZE, 0);
        task.join().unwrap();
        assert!(frozen["data"]["bytes_written"].as_u64().unwrap() > 65536);
        assert_eq!(frozen["data"]["sample_count"], 10);
        assert_eq!(frozen["coverage"]["truncated"], true);
        assert_eq!(frozen["data"]["gaps"].as_array().unwrap().len(), 32);
        fs::copy(format!("{FACTS}/save.policy.json"), tree.path("policy")).unwrap();
        let result = run(&["assert", "--run", "run", "--policy", "policy"], 3);
        assert_eq!(
            result["data"]["candidate"]["run_id"],
            frozen["data"]["run_id"]
        );
    }
}

#[test]
fn comparison_confidence_respects_policy_boundaries_and_failure_priority() {
    let tree = Checkout::new();
    let mut data = fixture("report");
    data["mode"] = json!("compare");
    data["baseline"] = data["candidate"].clone();
    data["gate"]["baseline"] = json!("pass");
    let count = data["checks"][1].clone();
    let mut timing = data["checks"][2].clone();
    timing["test"] = json!("change_bp_lte");
    timing["limit"] = json!(-2000);
    timing["reduce"] = json!("median");
    timing["baseline_values"] = json!([100, 100, 100]);
    let compare = |data: &Value, exit| {
        tree.answer(json!({"ok":true,"data":data}));
        tree.json(
            &[
                "compare",
                "--baseline",
                "run file",
                "--candidate",
                "run file",
                "--policy",
                "policy",
            ],
            exit,
        )["data"]
            .take()
    };
    for (values, status, exit, expected) in [
        ([70, 75, 80], "pass", 0, "pass"),
        ([70, 75, 81], "pass", 3, "inconclusive"),
        ([80, 85, 90], "fail", 3, "inconclusive"),
        ([81, 85, 90], "fail", 1, "fail"),
    ] {
        timing["candidate_values"] = json!(values);
        timing["status"] = json!(status);
        data["checks"] = json!([timing, count]);
        data["status"] = json!(status);
        data["exit_code"] = json!(i32::from(status == "fail"));
        let report = compare(&data, exit);
        assert_eq!(report["status"], expected);
        assert_eq!(report["checks"][1], count);
        let row = &report["checks"][0];
        assert_eq!(row["status"], expected);
        assert_eq!(
            row["confidence"],
            if exit == 3 {
                json!({"rationale":"timing_noise","additional_trials":2})
            } else {
                json!({"rationale":"consistent_trials","additional_trials":0})
            }
        );
    }
    timing["test"] = json!("delta_lte");
    timing["limit"] = json!(-20);
    timing["baseline_values"] = json!([100, 100, 120]);
    data["checks"] = json!([timing, count]);
    data["checks"][1]["status"] = json!("fail");
    let report = compare(&data, 1);
    assert_eq!(report["checks"][0]["status"], "inconclusive");
    assert_eq!(report["checks"][1], data["checks"][1]);
    data["checks"][1] = count;
    data["gate"]["candidate"] = json!("fail");
    assert_eq!(compare(&data, 1)["status"], "fail");
}
