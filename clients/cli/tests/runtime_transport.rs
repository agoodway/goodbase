#![cfg(all(target_os = "linux", feature = "runtime-local"))]
mod common;

use rustix::process::geteuid;
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::{
    fs::{self, DirBuilder, Permissions},
    io::{ErrorKind, Read, Write},
    os::unix::{
        ffi::OsStrExt,
        fs::{DirBuilderExt, MetadataExt, PermissionsExt, symlink},
        net::{UnixListener, UnixStream},
    },
    path::{Path, PathBuf},
    process::{Command, Output},
    thread,
    time::{Duration, Instant},
};
use tempfile::TempDir;

const ID: &str = "ri_7946ced45017407cabb113734120fced";
const OTHER: &str = "ri_00000000000000000000000000000002";
const PID: &str = "pr_85a67376ab03403a9b9a91ef115f2484";

#[test]
fn copied_cases_match_wire_when_runtime_is_installed() {
    let app = Path::new("../../app/apps/goodbase_runtime");
    if !app.try_exists().unwrap() {
        return;
    }
    for dir in ["requests", "responses", "invalid"] {
        for entry in fs::read_dir(Path::new("tests/fixtures/wire").join(dir)).unwrap() {
            let entry = entry.unwrap();
            let original = app
                .join("test/fixtures/wire")
                .join(dir)
                .join(entry.file_name());
            assert!(
                fs::read(entry.path()).unwrap() == fs::read(&original).unwrap(),
                "WIRE drift in {original:?}"
            );
        }
    }
}

fn fixture(dir: &str, file: &str) -> Value {
    serde_json::from_slice(&fs::read(format!("tests/fixtures/wire/{dir}/{file}.json")).unwrap())
        .unwrap()
}

struct Checkout {
    root: TempDir,
    dir: PathBuf,
    tree: String,
}

impl Drop for Checkout {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.dir);
    }
}
impl Checkout {
    fn new() -> Self {
        let root = tempfile::tempdir().unwrap();
        let app = root.path().join("app");
        fs::create_dir_all(app.join("apps/nested")).unwrap();
        for file in ["mix.exs", "umbrella_apps.exs"] {
            fs::write(app.join(file), "raise \"private\"").unwrap();
        }
        let digest = format!(
            "{:x}",
            Sha256::digest(app.canonicalize().unwrap().as_os_str().as_bytes())
        );
        let uid = geteuid().as_raw();
        let private = PathBuf::from(format!("/tmp/gbr-{uid}"));
        if let Err(e) = DirBuilder::new().mode(0o700).create(&private) {
            assert_eq!(e.kind(), ErrorKind::AlreadyExists);
        }
        let meta = fs::symlink_metadata(&private).unwrap();
        assert!(meta.is_dir() && meta.uid() == uid && meta.mode() & 0o7777 == 0o700);
        let dir = private.join(&digest[..24]);
        DirBuilder::new().mode(0o700).create(&dir).unwrap();
        Self {
            root,
            dir,
            tree: format!("wt_{digest}"),
        }
    }
    fn path(&self, id: &str) -> PathBuf {
        self.dir.join(format!("{}.sock", &id[3..]))
    }
    fn bind(&self, id: &str) -> UnixListener {
        let path = self.path(id);
        let listener = UnixListener::bind(&path).unwrap();
        fs::set_permissions(path, Permissions::from_mode(0o600)).unwrap();
        listener
    }
    fn cli(&self, args: &[&str]) -> Output {
        Command::new(common::stock_binary())
            .current_dir(self.root.path().join("app/apps/nested"))
            .env_clear()
            .env("PORT", "9999")
            .env(common::var("URL"), "private-http")
            .env(common::var("API_KEY"), "private-credential")
            .env(common::var("TIMEOUT"), "private")
            .arg("runtime")
            .args(args)
            .output()
            .unwrap()
    }
    fn json(&self, args: &[&str]) -> Value {
        let out = self.cli(&[args, &["--json"]].concat());
        assert!(out.stderr.is_empty(), "{:?}", out.stderr);
        let text = String::from_utf8(out.stdout).unwrap();
        assert!(
            text.ends_with('\n') && text.lines().count() == 1 && !text.contains("private"),
            "{text}"
        );
        let result: Value = serde_json::from_str(&text).unwrap();
        assert_eq!(
            out.status.code(),
            Some(if result["ok"] == true { 0 } else { 1 })
        );
        result
    }
    fn response(&self, id: &str, name: &str) -> Value {
        let mut v = fixture("responses", name);
        v["worktree_id"] = json!(self.tree);
        if !v["runtime_id"].is_null() {
            v["runtime_id"] = json!(id);
        }
        v
    }
    fn serve(&self, id: &str, replies: Vec<Value>) -> thread::JoinHandle<()> {
        let listener = self.bind(id);
        let tree = self.tree.clone();
        let id = id.to_owned();
        thread::spawn(move || {
            for reply in replies {
                let (mut stream, request) = accept(&listener);
                let op = reply["operation"].as_str().unwrap();
                let mut expected = fixture("requests", op);
                expected["worktree_id"] = json!(tree);
                expected["runtime_id"] = json!(id);
                let budget = request["budget_ms"].as_u64().unwrap();
                assert!((1..=if op == "hello" { 150 } else { 1000 }).contains(&budget));
                expected["budget_ms"] = json!(budget);
                assert_eq!(request, expected);
                stream
                    .write_all(&frame(&serde_json::to_vec(&reply).unwrap()))
                    .unwrap();
            }
        })
    }
}

fn accept(listener: &UnixListener) -> (UnixStream, Value) {
    listener.set_nonblocking(true).unwrap();
    let start = Instant::now();
    let mut stream = loop {
        match listener.accept() {
            Ok((socket, _)) => break socket,
            Err(e)
                if e.kind() == ErrorKind::WouldBlock
                    && start.elapsed() < Duration::from_secs(4) =>
            {
                thread::sleep(Duration::from_millis(1))
            }
            Err(e) => panic!("expected connection: {e}"),
        }
    };
    stream
        .set_read_timeout(Some(Duration::from_secs(2)))
        .unwrap();
    let mut header = [0; 4];
    stream.read_exact(&mut header).unwrap();
    let len = u32::from_be_bytes(header) as usize;
    assert!((1..=4096).contains(&len));
    let mut body = vec![0; len];
    stream.read_exact(&mut body).unwrap();
    (stream, serde_json::from_slice(&body).unwrap())
}
fn frame(body: &[u8]) -> Vec<u8> {
    [&(body.len() as u32).to_be_bytes()[..], body].concat()
}

#[test]
fn every_inspection_preserves_server_metadata_gaps_and_typed_errors() {
    let c = Checkout::new();
    let cases = [
        ("overview", vec!["overview"]),
        ("health", vec!["health"]),
        (
            "supervision",
            vec!["supervision", "--root", "core", "--depth=0"],
        ),
        ("processes", vec!["processes", "--limit", "1"]),
        ("process", vec!["process", PID]),
        ("components", vec!["components"]),
        ("component", vec!["component", "core.settings_cache"]),
        ("access_denied", vec!["process", PID]),
        ("busy", vec!["overview"]),
        ("stale_instance", vec!["component", "core.settings_cache"]),
    ];
    let mut replies: Vec<_> = cases.iter().map(|(name, _)| c.response(ID, name)).collect();
    replies.push(c.response(ID, "processes"));
    let server = c.serve(ID, replies);
    for (name, mut args) in cases {
        args.extend(["--instance", ID, "--target=local"]);
        assert_eq!(c.json(&args), c.response(ID, name));
    }
    let human = c.cli(&["processes", "--limit=1", "--instance", ID]);
    let text = String::from_utf8(human.stdout).unwrap();
    for token in [
        ID,
        "partial",
        "sample_limit",
        "2026-12-13T15:00:01.180Z",
        PID,
    ] {
        assert!(text.contains(token), "{text}");
    }
    server.join().unwrap();
}

#[test]
fn canonical_checkout_aggregate_and_restart_do_not_cross_route() {
    let a = Checkout::new();
    let b = Checkout::new();
    assert_ne!(a.tree, b.tree);
    assert_eq!(a.json(&[])["data"], json!({"instances":[],"stale_count":0}));
    assert_eq!(a.json(&["overview"])["error"]["code"], "not_running");
    let alias = a.root.path().join("other");
    symlink(b.root.path(), &alias).unwrap();
    drop(b.bind(OTHER));
    let server = b.serve(
        ID,
        vec![
            b.response(ID, "hello"),
            b.response(ID, "hello"),
            b.response(ID, "health"),
        ],
    );
    let discovery = a.json(&["discover", "--worktree", alias.to_str().unwrap()]);
    let mut expected = b.response(ID, "discover");
    for key in ["captured_at", "duration_ms"] {
        expected[key] = discovery[key].clone();
    }
    assert_eq!(discovery, expected);
    assert_eq!(b.json(&["health"]), b.response(ID, "health"));
    server.join().unwrap();
    assert!(b.path(OTHER).exists());
    assert_eq!(
        b.json(&["health", "--instance", ID])["error"]["code"],
        "stale_instance"
    );
    assert_eq!(
        b.json(&["discover", "--instance", ID])["error"]["code"],
        "stale_instance"
    );
    assert_eq!(
        a.json(&["--worktree", "./app"])["error"]["code"],
        "invalid_worktree"
    );
}

#[test]
fn multiple_instances_require_a_pin_and_pinned_discovery_probes_only_one() {
    let c = Checkout::new();
    let first = c.serve(ID, vec![c.response(ID, "hello"); 3]);
    let second = c.serve(
        OTHER,
        vec![
            c.response(OTHER, "hello"),
            c.response(OTHER, "hello"),
            c.response(OTHER, "health"),
        ],
    );
    let rows = c.json(&[]);
    assert_eq!(rows["data"]["instances"][0]["runtime_id"], OTHER);
    assert_eq!(rows["data"]["instances"][1]["runtime_id"], ID);
    assert_eq!(c.json(&["overview"])["error"]["code"], "ambiguous_instance");
    assert_eq!(
        c.json(&["discover", "--instance", ID])["data"]["instances"]
            .as_array()
            .unwrap()
            .len(),
        1
    );
    assert_eq!(
        c.json(&["health", "--instance", OTHER]),
        c.response(OTHER, "health")
    );
    first.join().unwrap();
    second.join().unwrap();
}

#[test]
fn unresolved_entries_block_selection_while_pins_bypass_siblings_and_overflow() {
    let c = Checkout::new();
    let server = c.serve(
        ID,
        vec![
            c.response(ID, "hello"),
            c.response(ID, "hello"),
            c.response(ID, "health"),
        ],
    );
    symlink(c.path(ID), c.path(OTHER)).unwrap();
    let partial = c.json(&[]);
    assert_eq!(
        partial["coverage"]["gaps"],
        json!([{"section":"discovery","code":"unsafe_endpoint","count":1}])
    );
    assert_eq!(partial["data"]["instances"][0]["runtime_id"], ID);
    assert_eq!(c.json(&["health"])["error"]["code"], "unsafe_endpoint");
    for i in 0..31 {
        fs::write(c.dir.join(i.to_string()), "").unwrap();
    }
    assert_eq!(c.json(&[])["error"]["code"], "discovery_limit");
    assert_eq!(
        c.json(&["health", "--instance", ID]),
        c.response(ID, "health")
    );
    server.join().unwrap();
}

#[test]
fn unsafe_modes_and_invalid_options_never_connect() {
    let c = Checkout::new();
    let listener = c.bind(ID);
    listener.set_nonblocking(true).unwrap();
    for args in [
        &["process", "<0.1.0>"][..],
        &["process", "pr_ABC"],
        &["process", PID, PID],
        &["component", "core"],
        &["component", "private.bad.id"],
        &["component", "Core.repo"],
        &["processes", "--limit", "0"],
        &["processes", "--limit=101"],
        &["processes", "--sort=cpu"],
        &["processes", "--limit", "1", "--limit=2"],
        &["processes", "--depth=0"],
        &["supervision", "--depth=3"],
        &["supervision", "--root", "other"],
        &["health", "--root=web"],
        &["supervision", "--depth", "--target=local", "1"],
        &["overview", "--socket", "private"],
        &[
            "components",
            "--instance",
            "ri_7946ced45017407cabb113734120fceD",
        ],
    ] {
        assert_eq!(c.json(args)["error"]["code"], "invalid_request", "{args:?}");
    }
    for (path, mode) in [(c.dir.clone(), 0o700), (c.path(ID), 0o600)] {
        fs::set_permissions(&path, Permissions::from_mode(mode | 0o040)).unwrap();
        assert_eq!(c.json(&[])["error"]["code"], "unsafe_endpoint");
        fs::set_permissions(path, Permissions::from_mode(mode)).unwrap();
    }
    assert_eq!(listener.accept().unwrap_err().kind(), ErrorKind::WouldBlock);
}

#[test]
fn malformed_frames_identity_mismatches_and_private_diagnostics_fail_closed() {
    let c = Checkout::new();
    let listener = c.bind(ID);
    let mut cases = vec![
        (vec![], "disconnected"),
        (vec![0, 0], "protocol_error"),
        (vec![0; 4], "protocol_error"),
        (65537u32.to_be_bytes().to_vec(), "protocol_error"),
        (vec![0, 0, 0, 3, 1], "protocol_error"),
        (frame(&[0xff]), "protocol_error"),
        (frame(b"{}{}"), "protocol_error"),
    ];
    let good = c.response(ID, "component");
    let mut trailing = frame(good.to_string().as_bytes());
    trailing.push(1);
    cases.push((trailing, "protocol_error"));
    let duplicate = good
        .to_string()
        .replace("\"entry_count\":", "\"entry_count\":0,\"entry_count\":");
    cases.push((frame(duplicate.as_bytes()), "protocol_error"));
    for (pointer, value, code) in [
        (
            "/worktree_id",
            json!(format!("wt_{}", "1".repeat(64))),
            "identity_mismatch",
        ),
        ("/runtime_id", json!(OTHER), "identity_mismatch"),
        ("/operation", json!("health"), "protocol_error"),
        ("/version", json!(2), "unsupported_version"),
        ("/data/id", json!("private.secret"), "protocol_error"),
        ("/data/metrics/entry_count", json!(-1), "protocol_error"),
        ("/coverage/complete", json!(false), "protocol_error"),
        ("/duration_ms", json!(1.5), "protocol_error"),
        (
            "/duration_ms",
            json!(9007199254740992_u64),
            "protocol_error",
        ),
    ] {
        let mut reply = good.clone();
        *reply.pointer_mut(pointer).unwrap() = value;
        cases.push((frame(reply.to_string().as_bytes()), code));
    }
    let mut leaked = c.response(ID, "busy");
    leaked["operation"] = json!("component");
    leaked["error"]["message"] = json!("private exception");
    cases.push((frame(leaked.to_string().as_bytes()), "protocol_error"));
    let mut extra = good.clone();
    extra["private"] = json!("private");
    extra["data"]["private"] = json!("private");
    let errors: Vec<_> = cases.iter().map(|(_, code)| *code).collect();
    let server = thread::spawn(move || {
        for (bytes, _) in cases {
            let (mut stream, _) = accept(&listener);
            stream.write_all(&bytes).unwrap();
        }
        accept(&listener)
            .0
            .write_all(&frame(extra.to_string().as_bytes()))
            .unwrap();
    });
    let args = ["component", "core.settings_cache", "--instance", ID];
    for code in errors {
        let result = c.json(&args);
        assert_eq!(result["error"]["code"], code);
        assert!(result["data"].is_null() && result["runtime_id"].is_null());
    }
    assert_eq!(c.json(&args), good);
    server.join().unwrap();
}

#[test]
fn trickling_reply_does_not_reset_the_deadline() {
    let c = Checkout::new();
    let listener = c.bind(ID);
    let server = thread::spawn(move || {
        let (mut stream, _) = accept(&listener);
        for byte in frame(&[b' '; 32]) {
            if stream.write_all(&[byte]).is_err() {
                break;
            }
            thread::sleep(Duration::from_millis(30));
        }
    });
    let start = Instant::now();
    let result = c.json(&["health", "--instance", ID, "--timeout-ms", "100"]);
    assert_eq!(result["error"]["code"], "timeout");
    assert_eq!(result["error"]["retryable"], true);
    assert!(start.elapsed() < Duration::from_millis(700));
    server.join().unwrap();
}

#[test]
fn hello_does_not_authorize_a_different_generation_or_skip_unresolved_peers() {
    let c = Checkout::new();
    let server = c.serve(
        ID,
        vec![c.response(ID, "hello"), c.response(OTHER, "health")],
    );
    let result = c.json(&["health"]);
    assert_eq!(result["error"]["code"], "identity_mismatch");
    assert!(result["runtime_id"].is_null());
    server.join().unwrap();

    let server = c.serve(OTHER, vec![c.response(OTHER, "unsupported_version")]);
    let result = c.json(&["discover"]);
    assert_eq!(result["error"]["code"], "unsupported_version");
    assert!(result["data"].is_null());
    server.join().unwrap();
}

#[test]
fn history_is_a_closed_overview_group() {
    let dir = Path::new("../../app/apps/goodbase_runtime/test/fixtures/history_v1");
    if !dir.exists() {
        return;
    }
    let load =
        |name: &str| serde_json::from_slice::<Value>(&fs::read(dir.join(name)).unwrap()).unwrap();
    let overview = load("overview.json");
    let invalid = load("invalid.json");
    for (mut reply, ok) in [
        (overview["old"].clone(), true),
        (overview["extended"].clone(), true),
        (invalid["unknown_group"]["response"].clone(), false),
        (invalid["incomplete_group"]["response"].clone(), false),
    ] {
        let checkout = Checkout::new();
        reply["worktree_id"] = json!(checkout.tree);
        reply["runtime_id"] = json!(ID);
        let server = checkout.serve(ID, vec![reply]);
        assert_eq!(checkout.json(&["overview", "--instance", ID])["ok"], ok);
        server.join().unwrap();
    }
}
