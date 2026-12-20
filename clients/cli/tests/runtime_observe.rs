mod common;

use serde_json::{Value, json};
use std::process::Command;

fn invoke(args: &[&str]) -> Command {
    let mut cmd = Command::new(common::stock_binary());
    cmd.env_clear()
        .env(common::var("URL"), "private-url")
        .env(common::var("API_KEY"), "private-key")
        .args(["runtime", "observe"])
        .args(args)
        .arg("--json");
    cmd
}

fn output(out: std::process::Output, exit: i32) -> Value {
    let text = String::from_utf8(out.stdout).unwrap();
    assert!(
        out.stderr.is_empty() && !text.contains("private"),
        "{out:?}",
        out = out.stderr
    );
    assert!(text.ends_with('\n') && text.lines().count() == 1);
    assert_eq!(out.status.code(), Some(exit), "{text}");
    serde_json::from_str(&text).unwrap()
}

#[cfg(not(all(target_os = "linux", feature = "runtime-local")))]
#[test]
fn observation_requires_local_support() {
    let code = if cfg!(target_os = "linux") {
        "disabled"
    } else {
        "unsupported_platform"
    };
    for verb in ["status", "start", "stop", "get", "events", "recent"] {
        let result = output(invoke(&[verb]).output().unwrap(), 1);
        assert_eq!(result["error"]["code"], json!(code));
    }
}

#[cfg(all(target_os = "linux", feature = "runtime-local"))]
mod local {
    use super::*;
    use rustix::process::geteuid;
    use sha2::{Digest, Sha256};
    use std::{
        fs::{self, DirBuilder, Permissions},
        io::{ErrorKind, Read, Write},
        os::unix::{
            ffi::OsStrExt,
            fs::{DirBuilderExt, MetadataExt, PermissionsExt},
            net::UnixListener,
        },
        path::{Path, PathBuf},
        process::Stdio,
        thread,
        time::Duration,
    };
    use tempfile::TempDir;

    const INSTANCE: &str = "ri_7946ced45017407cabb113734120fced";
    const OBS: &str = "obs_00000000000000000000000000000001_00000000000000000000000000000001";
    const ROOT: &str = "root_00000000000000000000000000000001";
    const TAG: &str = "--ECAwQFBgcICQoLDA0ODw";
    const VIEW: &str = "GoodBaseWeb.AccountSettingsLive";
    const WIRE: &str = include_str!("fixtures/observe/observe_events.json");

    #[test]
    fn wire_copy_matches_runtime_when_installed() {
        let app = Path::new("../../app/apps/goodbase_runtime");
        if app.exists() {
            assert_eq!(
                WIRE,
                fs::read_to_string(app.join("test/fixtures/wire/responses/observe_events.json"))
                    .unwrap()
            );
        }
    }

    fn page() -> Value {
        let mut data = serde_json::from_str::<Value>(WIRE).unwrap()["data"].take();
        data["expires_us"] = json!(120990000);
        data["grace_ms"] = json!(0);
        data["examined"] = json!(6);
        data["coverage"]["trace"] = json!("clear");
        data
    }

    fn session() -> Value {
        let mut data = page();
        for key in ["events", "examined", "snapshot", "next_cursor"] {
            data.as_object_mut().unwrap().remove(key);
        }
        data
    }

    struct Server {
        root: TempDir,
        socket_dir: PathBuf,
        listener: UnixListener,
        tree: String,
    }
    impl Drop for Server {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.socket_dir);
        }
    }
    impl Server {
        fn new() -> Self {
            let root = tempfile::tempdir().unwrap();
            let app = root.path().join("app");
            fs::create_dir(&app).unwrap();
            for name in ["mix.exs", "umbrella_apps.exs"] {
                fs::write(app.join(name), "").unwrap();
            }
            let digest = format!(
                "{:x}",
                Sha256::digest(app.canonicalize().unwrap().as_os_str().as_bytes())
            );
            let uid = geteuid().as_raw();
            let dir = PathBuf::from(format!("/tmp/gbr-{uid}"));
            if let Err(e) = DirBuilder::new().mode(0o700).create(&dir) {
                assert_eq!(e.kind(), ErrorKind::AlreadyExists);
            }
            let m = fs::symlink_metadata(&dir).unwrap();
            assert!(m.is_dir() && m.uid() == uid && m.mode() & 0o7777 == 0o700);
            let socket_dir = dir.join(&digest[..24]);
            DirBuilder::new().mode(0o700).create(&socket_dir).unwrap();
            let listener = bind(socket_dir.as_path(), INSTANCE);
            listener.set_nonblocking(true).unwrap();
            Self {
                root,
                socket_dir,
                listener,
                tree: format!("wt_{digest}"),
            }
        }

        fn request(
            &self,
            args: &[&str],
            params: Value,
        ) -> (std::process::Child, std::os::unix::net::UnixStream) {
            let mut child = invoke(args)
                .args(["--instance", INSTANCE, "--target=local"])
                .current_dir(self.root.path())
                .stdout(Stdio::piped())
                .stderr(Stdio::piped())
                .spawn()
                .unwrap();
            let mut stream = loop {
                match self.listener.accept() {
                    Ok((s, _)) => break s,
                    Err(e) if e.kind() == ErrorKind::WouldBlock => {
                        assert!(
                            child.try_wait().unwrap().is_none(),
                            "no connection for {args:?}"
                        );
                        thread::sleep(Duration::from_millis(1));
                    }
                    Err(e) => panic!("{e}"),
                }
            };
            stream
                .set_read_timeout(Some(Duration::from_secs(2)))
                .unwrap();
            let mut header = [0; 4];
            stream.read_exact(&mut header).unwrap();
            let size = u32::from_be_bytes(header) as usize;
            assert!((1..=4096).contains(&size));
            let mut bytes = vec![0; size];
            stream.read_exact(&mut bytes).unwrap();
            let request: Value = serde_json::from_slice(&bytes).unwrap();
            let op = format!("observe.{}", args[0]);
            assert!(matches!(request["budget_ms"].as_u64(), Some(1..=1000)));
            assert_eq!(
                request,
                json!({"version":1,"operation":op,"params":params,"runtime_id":INSTANCE,
            "worktree_id":self.tree,"budget_ms":request["budget_ms"]})
            );
            (child, stream)
        }

        fn exchange(&self, args: &[&str], params: Value, data: Value, exit: i32) -> Value {
            let (child, mut stream) = self.request(args, params);
            let op = format!("observe.{}", args[0]);
            let mut reply: Value = serde_json::from_str(if data.is_null() {
                include_str!("fixtures/wire/responses/busy.json")
            } else {
                WIRE
            })
            .unwrap();
            reply["operation"] = json!(op);
            reply["worktree_id"] = json!(self.tree);
            if !data["next_cursor"].is_null()
                || matches!(
                    data["coverage"]["state"].as_str(),
                    Some("pending" | "partial" | "unknown")
                )
            {
                reply["coverage"] = json!({"scope":"local_node","complete":false,"truncated":!data["next_cursor"].is_null(),
                "gaps":[{"section":"observation","code":if data["next_cursor"].is_null() { "unavailable" } else { "row_limit" },"count":null}]});
            }
            reply["data"] = data;
            let bytes = serde_json::to_vec(&reply).unwrap();
            stream
                .write_all(&(bytes.len() as u32).to_be_bytes())
                .unwrap();
            stream.write_all(&bytes).unwrap();
            drop(stream);
            output(child.wait_with_output().unwrap(), exit)
        }
    }

    fn bind(dir: &Path, id: &str) -> UnixListener {
        let path = dir.join(format!("{}.sock", &id[3..]));
        let listener = UnixListener::bind(&path).unwrap();
        fs::set_permissions(path, Permissions::from_mode(0o600)).unwrap();
        listener
    }

    #[test]
    fn pins_one_instance_and_retries_only_on_explicit_start() {
        let s = Server::new();
        let _other = bind(
            s.socket_dir.as_path(),
            "ri_00000000000000000000000000000002",
        );
        let status = json!({"schema":"observation.v1","epoch":page()["epoch"],"anchor_utc":"2026-12-13T15:00:00.000000Z",
        "oldest_seq":null,"latest_seq":"0","enabled":["lv","db"],"losses":[],"limits":{"events":10000},"occupancy":{"events":0}});
        assert_eq!(
            s.exchange(&["status"], json!({}), status.clone(), 0)["data"],
            status
        );
        let args = [
            "start",
            "--tab",
            TAG,
            "--view",
            VIEW,
            "--event=save",
            "--ttl-ms",
            "120000",
            "--grace-ms=0",
            "--key",
            "trial-01",
        ];
        let params = json!({"tab":TAG,"view":VIEW,"event":"save","ttl_ms":120000,"grace_ms":0,"key":"trial-01"});
        let (child, stream) = s.request(&args, params.clone());
        drop(stream);
        let lost = output(child.wait_with_output().unwrap(), 1);
        assert_eq!(lost["error"]["code"], "disconnected");
        assert_eq!(
            s.listener.accept().unwrap_err().kind(),
            ErrorKind::WouldBlock
        );

        let mut open = session();
        open["state"] = json!("open");
        open["coverage"]["state"] = json!("pending");
        open["match"] = json!("armed");
        for key in ["root_id", "root_event_id", "revision"] {
            open[key] = Value::Null;
        }
        for key in ["stop_seq", "seal_us", "close_us"] {
            open["bounds"][key] = Value::Null;
        }
        let mut raw = open.clone();
        raw["selector"]["tab"] = json!(TAG);
        raw["key"] = json!("trial-01");
        assert_eq!(s.exchange(&args, params.clone(), raw, 0)["data"], open);
        for verb in ["stop", "get"] {
            assert_eq!(
                s.exchange(&[verb, OBS], json!({"observation_id":OBS}), session(), 0)["data"],
                session()
            );
        }
        assert_eq!(s.exchange(&args, params, session(), 0)["data"], session());
        open["selector"] = json!({"mode":"window"});
        open["match"] = json!("window");
        assert_eq!(
            s.exchange(
                &["start", "--window"],
                json!({"window":true}),
                open.clone(),
                0
            )["data"],
            open
        );
        assert_eq!(
            s.exchange(&["status"], json!({}), Value::Null, 1)["error"]["code"],
            "busy"
        );
    }

    #[test]
    fn pages_resume_after_empty_scans_and_replay_the_same_snapshot() {
        let s = Server::new();
        let mut data = page();
        let snapshot = data["snapshot"].as_str().unwrap().to_owned();
        let mut events = data["events"].take();
        data["events"] = json!([]);
        data["examined"] = json!(1);
        let cursor = "a".repeat(2048);
        data["next_cursor"] = json!(cursor);
        let args = [
            "events",
            OBS,
            "--limit=4",
            "--kind",
            "db.query",
            "--root",
            ROOT,
        ];
        let params = json!({"observation_id":OBS,"root":ROOT,"limit":4,"kind":"db.query"});
        let first = s.exchange(&args, params.clone(), data.clone(), 0);
        assert_eq!(first["data"], data);
        assert_eq!(first["coverage"]["truncated"], true);
        let mut replay = params.clone();
        replay["snapshot"] = json!(snapshot);
        assert_eq!(
            s.exchange(
                &[&args[..], &["--snapshot", &snapshot]].concat(),
                replay,
                data.clone(),
                0
            ),
            first
        );
        let mut resume = params;
        resume["cursor"] = json!(cursor);
        data["next_cursor"] = Value::Null;
        data["examined"] = json!(5);
        events[1]["attrs"]["sql"] = json!("private-query");
        events[1]["equality"] = json!("private-digest");
        data["events"] = json!(&events.as_array().unwrap()[1..5]);
        let result = s.exchange(
            &[&args[..], &["--cursor", &cursor]].concat(),
            resume,
            data,
            0,
        );
        assert_eq!(
            result["data"]["events"],
            json!(&page()["events"].as_array().unwrap()[1..5])
        );
        let recent = json!({"schema":"observation.v1","epoch":first["data"]["epoch"],"coverage":first["data"]["coverage"],
        "events":page()["events"],"examined":6,"snapshot":snapshot,"next_cursor":null});
        assert_eq!(
            s.exchange(
                &["recent", "--since-ms=5000", "--root", ROOT],
                json!({"since_ms":5000,"root":ROOT}),
                recent.clone(),
                0
            )["data"],
            recent
        );
    }

    #[test]
    fn preserves_partial_evidence_and_evicted_ranges() {
        let s = Server::new();
        let mut data = page();
        data["missing"] = json!(["1", "2"]);
        data["events"].as_array_mut().unwrap().drain(..2);
        data["examined"] = json!(4);
        data["coverage"]["state"] = json!("partial");
        data["coverage"]["gaps"] = json!([{
            "family":"db", "reason":"handler_down", "scope":"node",
            "count":1, "impact":"possible", "interval_us":[990000,1180000]
        }]);
        let result = s.exchange(
            &["events", OBS],
            json!({"observation_id":OBS}),
            data.clone(),
            0,
        );
        assert_eq!(result["coverage"]["complete"], false);
        assert_eq!(result["data"], data);
    }

    #[test]
    fn rejects_malformed_or_misdirected_data_before_rendering() {
        let s = Server::new();
        for (path, value) in [
            ("/epoch", json!("ep_00000000000000000000000000000002")),
            (
                "/observation_id",
                json!("obs_00000000000000000000000000000001_00000000000000000000000000000002"),
            ),
            ("/bounds/after_seq", json!(0)),
            ("/events/1/seq", json!("1")),
            ("/events/1/emitter_seq", json!(2)),
            ("/events/1/attrs/queue_us", json!("private")),
            ("/events/1/kind", json!("beam.call")),
            (
                "/events/1/root_id",
                json!("root_00000000000000000000000000000002"),
            ),
            ("/examined", json!(2001)),
            ("/coverage/trace", json!(false)),
            ("/snapshot", json!("x".repeat(2049))),
        ] {
            let mut data = page();
            *data.pointer_mut(path).unwrap() = value;
            let result = s.exchange(&["events", OBS], json!({"observation_id":OBS}), data, 1);
            assert_eq!(result["error"]["code"], "protocol_error", "{path}");
        }
        for k in [
            "revision",
            "root_id",
            "root_event_id",
            "expires_us",
            "grace_ms",
            "next_cursor",
        ] {
            let mut data = page();
            data.as_object_mut().unwrap().remove(k);
            assert_eq!(
                s.exchange(&["events", OBS], json!({"observation_id":OBS}), data, 1)["error"]["code"],
                "protocol_error"
            );
        }
    }

    #[test]
    fn rejects_invalid_arguments_before_discovery() {
        let empty = tempfile::tempdir().unwrap();
        for args in [
            vec!["status", "--window"],
            vec!["get"],
            vec!["get", "current"],
            vec!["stop"],
            vec!["events"],
            vec!["get", "--target=local", OBS],
            vec!["stop", OBS, "--limit=2"],
            vec!["start"],
            vec!["start", "--window=true"],
            vec!["start", "--tab", TAG, "--view", VIEW],
            vec!["start", "--event", "save", "--window"],
            vec![
                "start", "--window", "--tab", TAG, "--view", VIEW, "--event", "save",
            ],
            vec![
                "start",
                "--tab",
                "AAECAwQFBgcICQoLDA0ODx",
                "--view",
                VIEW,
                "--event",
                "save",
            ],
            vec!["start", "--window", "--ttl-ms=999"],
            vec!["start", "--window", "--grace-ms=5001"],
            vec!["start", "--window", "--key", "private key"],
            vec!["start", "--window", "--key", &"a".repeat(65)],
            vec!["recent"],
            vec!["recent", "--since-ms=0"],
            vec!["recent", "--since-ms=300001"],
            vec!["recent", "--since-ms", "--target=local", "500"],
            vec!["events", OBS, "--root", "root_1"],
            vec!["events", OBS, "--cursor", "x", "--snapshot", "y"],
            vec!["events", OBS, "--snapshot", &"s".repeat(2049)],
            vec!["events", OBS, "--limit=0"],
            vec!["events", OBS, "--limit=201"],
            vec!["events", OBS, "--kind=beam.call"],
        ] {
            let out = invoke(&args).current_dir(empty.path()).output().unwrap();
            assert_eq!(
                output(out, 1)["error"]["code"],
                "invalid_request",
                "{args:?}"
            );
        }
    }
}
