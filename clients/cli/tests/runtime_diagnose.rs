mod common;

use serde_json::{Value, json};
use std::process::{Command, Output};

const OBS: &str = "obs_00000000000000000000000000000001_00000000000000000000000000000003";

fn invoke(args: &[&str]) -> Command {
    let mut cmd = Command::new(common::stock_binary());
    cmd.env_clear()
        .env(common::var("API_KEY"), "private-key")
        .env(common::var("URL"), "private-url")
        .args(["runtime", "diagnose"])
        .args(args);
    cmd
}

fn output(out: Output, exit: i32) -> String {
    let text = String::from_utf8(out.stdout).unwrap();
    assert_eq!(out.status.code(), Some(exit), "{text}");
    assert!(out.stderr.is_empty() && !text.contains("private"));
    text
}

fn json_output(out: Output, exit: i32) -> Value {
    let text = output(out, exit);
    assert!(text.ends_with('\n') && text.lines().count() == 1);
    serde_json::from_str(&text).unwrap()
}

#[cfg(not(all(target_os = "linux", feature = "runtime-local")))]
#[test]
fn requires_local_support() {
    let out = invoke(&["--observation", OBS, "--json"]).output().unwrap();
    let code = if cfg!(target_os = "linux") {
        "disabled"
    } else {
        "unsupported_platform"
    };
    assert_eq!(json_output(out, 1)["error"]["code"], json!(code));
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

    const INSTANCE: &str = "ri_7946ced45017407cabb113734120fced";
    const ROOT: &str = "root_00000000000000000000000000000001";
    const REV: &str = "rev_00000000000000000000000000000001";
    const STOP: &str = "ev_00000000000000000000000000000006";
    const INDEX: &str = include_str!("runtime_diagnose/index.json");
    const FOCUS: &str = include_str!("runtime_diagnose/focus.json");
    const PARTIAL: &str = include_str!("runtime_diagnose/partial.json");

    #[test]
    fn matches_installed_report_fixtures() {
        let app = Path::new("../../app/apps/goodbase_runtime");
        if app.exists() {
            for (name, raw) in [("index", INDEX), ("focus", FOCUS), ("partial", PARTIAL)] {
                assert_eq!(
                    raw,
                    fs::read_to_string(app.join(format!("test/fixtures/diagnostics/{name}.json")))
                        .unwrap()
                );
            }
        }
    }

    #[test]
    fn rejects_invalid_arguments_before_worktree_lookup() {
        for args in [
            &[][..],
            &["--observation", "obs_private"],
            &["--observation", OBS, "--limit", "0"],
            &["--observation", OBS, "--limit=51"],
            &["--observation", OBS, "--limit=+1"],
            &["--observation", OBS, "--focus", REV],
            &["--observation", OBS, "--focus=ev_1"],
            &["--observation", OBS, "--snapshot", "cursor_private"],
            &["--observation", OBS, "--revision", REV],
            &["--observation", OBS, "--observation", OBS],
            &["--observation", "--target", "local", OBS],
            &[
                "--observation",
                OBS,
                "--focus",
                "--instance",
                INSTANCE,
                ROOT,
            ],
            &["--observation", OBS, "--focus"],
            &["--observation", OBS, "private"],
        ] {
            let out = invoke(args)
                .args(["--json", "--worktree", "/private-missing"])
                .output()
                .unwrap();
            assert_eq!(
                json_output(out, 1)["error"]["code"],
                "invalid_request",
                "{args:?}"
            );
        }
    }

    fn fixture(raw: &str) -> Value {
        serde_json::from_str(raw).unwrap()
    }

    fn envelope(data: Value) -> Value {
        let mut reply = fixture(include_str!("fixtures/wire/responses/diagnose.json"));
        let mut gaps = vec![];
        if data["coverage"]["status"] != "complete" {
            gaps.push(json!({"section":"observation","code":"unavailable","count":null}));
        }
        if data["truncated"] == true {
            gaps.push(json!({"section":"observation","code":"row_limit","count":null}));
        }
        reply["coverage"] = json!({"scope":"local_node","complete":gaps.is_empty(),"truncated":data["truncated"],"gaps":gaps});
        reply["data"] = data;
        reply
    }

    fn exchange(args: &[&str], params: Value, mut reply: Value) -> Output {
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
        struct SocketDir(PathBuf);
        impl Drop for SocketDir {
            fn drop(&mut self) {
                let _ = fs::remove_dir_all(&self.0);
            }
        }
        let socket_dir = SocketDir(socket_dir);
        let path = socket_dir.0.join(format!("{}.sock", &INSTANCE[3..]));
        let listener = UnixListener::bind(&path).unwrap();
        fs::set_permissions(path, Permissions::from_mode(0o600)).unwrap();
        listener.set_nonblocking(true).unwrap();
        let mut child = invoke(args)
            .args(["--instance", INSTANCE, "--target=local"])
            .current_dir(root.path())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .unwrap();
        let mut stream = loop {
            match listener.accept() {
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
        let n = u32::from_be_bytes(header) as usize;
        assert!((1..=4096).contains(&n));
        let mut bytes = vec![0; n];
        stream.read_exact(&mut bytes).unwrap();
        let req: Value = serde_json::from_slice(&bytes).unwrap();
        reply["worktree_id"] = json!(format!("wt_{digest}"));
        assert!(matches!(req["budget_ms"].as_u64(), Some(1..=1000)));
        assert_eq!(
            req,
            json!({"version":1,"operation":"diagnose","params":params,"runtime_id":INSTANCE,
            "worktree_id":reply["worktree_id"],"budget_ms":req["budget_ms"]})
        );
        let bytes = serde_json::to_vec(&reply).unwrap();
        stream
            .write_all(&(bytes.len() as u32).to_be_bytes())
            .unwrap();
        if bytes.len() <= 65536 {
            stream.write_all(&bytes).unwrap();
        }
        drop(stream);
        child.wait_with_output().unwrap()
    }

    fn focused(data: Value, json: bool) -> Output {
        let mut args = vec![
            "--observation",
            OBS,
            "--snapshot",
            REV,
            "--focus",
            ROOT,
            "--limit=50",
        ];
        if json {
            args.push("--json");
        }
        exchange(
            &args,
            json!({"observation_id":OBS,"focus":ROOT,"revision":REV,"limit":50}),
            envelope(data),
        )
    }

    #[test]
    fn exact_reports_with_revision_root_or_terminal() {
        let index = fixture(INDEX);
        let out = exchange(
            &["--observation", OBS, "--json"],
            json!({"observation_id":OBS}),
            envelope(index.clone()),
        );
        assert_eq!(json_output(out, 0)["data"], index);
        for raw in [FOCUS, PARTIAL] {
            let data = fixture(raw);
            assert_eq!(json_output(focused(data.clone(), true), 0)["data"], data);
        }
        let mut data = fixture(FOCUS);
        data["findings"].as_array_mut().unwrap().truncate(1);
        data["owners"].as_array_mut().unwrap().truncate(1);
        data["omitted_owners"] = json!(1);
        data["coverage"]["gaps"].as_array_mut().unwrap().truncate(1);
        data["coverage"]["omitted_gaps"] = json!(1);
        data["omitted_findings"] = json!(2);
        data["truncated"] = json!(true);
        let out = exchange(
            &[
                &format!("--observation={OBS}"),
                "--focus",
                STOP,
                "--limit",
                "1",
                "--json",
            ],
            json!({"observation_id":OBS,"focus":STOP,"limit":1}),
            envelope(data.clone()),
        );
        assert_eq!(json_output(out, 0)["data"], data);
    }

    #[test]
    fn index_and_empty_scope() {
        let mut data = fixture(INDEX);
        let human = |d| {
            output(
                exchange(
                    &["--observation", OBS],
                    json!({"observation_id":OBS}),
                    envelope(d),
                ),
                0,
            )
        };
        let text = human(data.clone());
        for s in [
            REV,
            ROOT,
            "AccountSettingsLive  save",
            "180000 us",
            "statements 3",
            "ad934bbee2f99ad9fa0e9d72b54c0eea",
        ] {
            assert!(text.contains(s), "{text}");
        }
        data["invocations"] = json!([]);
        assert!(human(data).contains("Invocations shown 0"));
    }

    #[test]
    fn shows_measured_timings_links_and_uncertainty() {
        let text = output(focused(fixture(FOCUS), false), 0);
        assert_eq!(text.matches("link confidence low").count(), 1);
        for s in [
            "completions 4  statements 3  controls 1",
            "execution",
            "35000 us",
            "checkout wait",
            "32000 us",
            "samples 1/4  missing 3",
            "begin",
            "db.total  70000 us",
            "link confidence low",
            "adjacent",
            "source_unavailable",
            "inspect_repeated_reads",
            "missing sites 3",
            "confidence high",
        ] {
            assert!(text.contains(s), "{s} in {text}");
        }
        let mut data = fixture(PARTIAL);
        data["focus"]["duration_us"] = Value::Null;
        let text = output(focused(data, false), 0);
        for s in [
            "partial",
            "equality_denied",
            "db.repeat  unknown  samples 0/3",
            "stop  unknown",
            "db.queries  4",
        ] {
            assert!(text.contains(s), "{text}");
        }
    }

    #[test]
    fn surviving_terminal_preserves_missing_ownership() {
        let mut data = fixture(PARTIAL);
        data["root_event_id"] = Value::Null;
        data["focus"]["missing_start"] = json!(true);
        data["focus"]["event_id"] = json!(STOP);
        data["unattributed"] = data["focus"]["db"].take();
        data["coverage"]["unattributed_queries"] = json!(4);
        data["focus"]["by_repo"] = json!([]);
        for k in ["owners", "renders", "repos", "findings"] {
            data[k] = json!([]);
        }
        data["render_status"] = json!("unknown");
        for c in data["finding_counts"].as_object_mut().unwrap().values_mut() {
            *c = json!({"complete":false,"count":0});
        }
        for m in data["metrics"].as_object_mut().unwrap().values_mut() {
            m["population"] = Value::Null;
            m["value"] = Value::Null;
            m["samples"] = json!(0);
            m["refs"] = json!([]);
            m["omitted_refs"] = json!(0);
            m["gaps"] = json!([{"code":"missing_start","lost":null}]);
        }
        let text = output(focused(data, false), 0);
        for s in [
            "missing start",
            "DB ownership unknown",
            "db.queries  unknown",
            "unattributed queries 4",
            "Renders  unknown",
        ] {
            assert!(text.contains(s), "{text}");
        }
    }

    fn enriched() -> Value {
        let mut d = fixture(FOCUS);
        d["focus"]["source"] = json!({"kind":"definition","path":"app/apps/goodbase_web/lib/goodbase_web/live/account_settings_live.ex","line":58});
        d["owners"][0]["source"] = d["focus"]["source"].clone();
        d["focus"]["queries"] = json!([{
            "event_id": d["focus"]["db"]["query_us"]["max_event_id"],
            "repo": "GoodBase.Repo", "operation": "UPDATE", "result": "ok",
            "query_us": 12345, "queue_us": null,
            "source": {"kind": "callsite", "path": "app/apps/goodbase/lib/goodbase/accounts.ex", "line": 397}
        }]);
        d["focus"]["omitted_queries"] = json!(2);
        d["renders"][0]["source_gap"] = json!("source_stale");
        d["coverage"]["gaps"][1]["code"] = json!("source_stale");
        let group = &mut d["owners"][0]["groups"][0];
        group["fingerprint"] = json!("q_0123456789abcdef0123456789abcdef");
        group["missing_sites"] = json!(0);
        group["omitted_sites"] = json!(0);
        group["sites"] = json!([{"kind":"callsite","path":"app/apps/goodbase/lib/goodbase/accounts.ex","line":395,"count":3}]);
        let group = group.clone();
        for (k, v) in group.as_object().unwrap() {
            d["findings"][1][k] = v.clone();
        }
        d["findings"][1]["hypothesis"] = json!("possible_loop");
        let mut volume = d["findings"][0].clone();
        volume.as_object_mut().unwrap().remove("duration_us");
        volume["id"] = json!("0123456789abcdef0123456789abcdef");
        volume["code"] = json!("db.volume");
        volume["next_action"] = json!("inspect_batching");
        volume["count"] = json!(3);
        volume["groups"] = json!([group]);
        volume["omitted_groups"] = json!(0);
        d["findings"].as_array_mut().unwrap().push(volume);
        d["finding_counts"]["db.volume"]["count"] = json!(1);
        d
    }

    #[test]
    fn enriched_locations_groups_and_hypotheses() {
        let mut data = enriched();
        assert_eq!(json_output(focused(data.clone(), true), 0)["data"], data);
        let text = output(focused(data.clone(), false), 0);
        for s in [
            "account_settings_live.ex:58",
            "accounts.ex:395  count 3",
            "UPDATE ok  execution 12345 us  wait unknown  app/apps/goodbase/lib/goodbase/accounts.ex:397",
            "hypothesis possible_loop",
            "source_stale",
            "q_0123456789abcdef0123456789abcdef",
        ] {
            assert!(text.contains(s), "{text}");
        }
        data["renders"][0]["source_gap"] = json!("source_limit");
        data["coverage"]["gaps"][1]["code"] = json!("source_limit");
        assert_eq!(json_output(focused(data.clone(), true), 0)["data"], data);
    }

    fn rejected(data: Value) {
        let reply = json_output(focused(data, true), 1);
        assert_eq!(reply["error"]["code"], "protocol_error");
        assert!(reply["data"].is_null());
    }

    #[test]
    fn rejects_untrusted_sites_and_projected_private_fields() {
        let data = enriched();
        for path in [
            "/private/file.ex",
            "app/apps/../lib/file.ex",
            "app/apps/a/lib/../private.ex",
            "app/apps/a/lib/./private.ex",
            "app/apps/a/lib//private.ex",
            "app/apps/a/lib/%2e%2e/private.ex",
            "app/apps/a/lib/private.exs",
            "app/apps/a/test/private.ex",
            "app/apps/a/lib/a\\private.ex",
        ] {
            let mut d = data.clone();
            d["focus"]["source"]["path"] = json!(path);
            rejected(d);
        }
        for (pointer, value) in [
            ("/focus/queries/0/source/path", json!("/private.ex")),
            ("/focus/queries/0/source/kind", json!("definition")),
            ("/focus/queries/0/query_us", json!(-1)),
            ("/focus/queries/0/operation", json!("private")),
            ("/owners/0/groups/0/sites/0/line", json!(0)),
            ("/findings/1/sites/0/count", json!(0)),
            ("/findings/3/groups/0/sites/0/path", json!("/private.ex")),
            (
                "/findings/1/fingerprint",
                json!("q_0123456789abcdef0123456789abcdeF"),
            ),
            ("/findings/1/hypothesis", json!("private")),
            ("/findings/1/next_action", json!("private")),
            ("/coverage/gaps/1/affects", json!(["db"])),
            ("/metrics/db.repeat/value", Value::Null),
            ("/build_id", json!("private")),
            ("/focus/db/query_us/sum", json!(-1)),
            ("/focus/source/kind", json!("callsite")),
            ("/renders/0/source_gap", json!("private")),
            ("/focus/module", json!("private\n")),
            ("/focus/by_repo/0/queue_us/max", json!("private")),
            ("/runtime_id", json!("ri_00000000000000000000000000000001")),
            ("/revision", json!("rev_00000000000000000000000000000002")),
            (
                "/observation_id",
                json!("obs_00000000000000000000000000000001_00000000000000000000000000000002"),
            ),
            ("/epoch", json!("ep_00000000000000000000000000000002")),
        ] {
            let mut d = data.clone();
            *d.pointer_mut(pointer).unwrap() = value;
            rejected(d);
        }
        let mut d = data.clone();
        d["focus"]["source_gap"] = json!("source_limit");
        rejected(d);
        let mut d = data.clone();
        d["owners"][0]["groups"][0]["sites"] = json!(vec![d["findings"][1]["sites"][0].clone(); 4]);
        rejected(d);
        let mut d = data.clone();
        d["focus"].as_object_mut().unwrap().remove("terminal_id");
        rejected(d);
        let mut d = data.clone();
        d["root_id"] = json!("root_00000000000000000000000000000002");
        d["focus"]["root_id"] = d["root_id"].clone();
        rejected(d);
        let mut d = data;
        d["owners"][0]["groups"][0]["sql"] = json!("private");
        let out = focused(d.clone(), false);
        assert_eq!(out.status.code(), Some(1));
        assert!(out.stdout.is_empty() && !String::from_utf8_lossy(&out.stderr).contains("private"));
        rejected(d);
        rejected(fixture(INDEX));
        let out = exchange(
            &["--observation", OBS, "--limit=1", "--json"],
            json!({"observation_id":OBS,"limit":1}),
            envelope(fixture(INDEX)),
        );
        assert_eq!(json_output(out, 1)["error"]["code"], "protocol_error");
    }

    #[test]
    fn typed_errors_and_oversize_use_transport_exit_mapping() {
        let mut denied = fixture(include_str!("fixtures/wire/responses/access_denied.json"));
        denied["operation"] = json!("diagnose");
        let call = |reply| {
            json_output(
                exchange(
                    &["--observation", OBS, "--json"],
                    json!({"observation_id":OBS}),
                    reply,
                ),
                1,
            )
        };
        assert_eq!(call(denied.clone())["error"]["code"], "access_denied");
        denied["error"] = json!({"code":"snapshot_expired","message":"Capture a new observation.","retryable":false,"action":"capture_again"});
        assert_eq!(call(denied.clone())["error"], denied["error"]);
        let mut large = envelope(fixture(INDEX));
        large["data"]["private"] = json!("x".repeat(65536));
        assert_eq!(call(large)["error"]["code"], "protocol_error");
    }
}
