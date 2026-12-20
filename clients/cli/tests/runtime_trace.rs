mod common;
use serde_json::{Value, json};
use std::process::{Command, Output};

fn invoke(args: &[&str]) -> Command {
    let mut cmd = Command::new(common::stock_binary());
    cmd.env_clear()
        .env(common::var("URL"), "private-url")
        .env(common::var("API_KEY"), "private-key")
        .args(["runtime", "trace"])
        .args(args);
    cmd
}

fn output(out: Output, exit: i32) -> Value {
    assert!(out.stderr.is_empty());
    let text = String::from_utf8(out.stdout).unwrap();
    assert!(text.ends_with('\n') && text.lines().count() == 1 && !text.contains("private"));
    assert_eq!(out.status.code(), Some(exit), "{text}");
    serde_json::from_str(&text).unwrap()
}

#[cfg(not(all(target_os = "linux", feature = "runtime-local")))]
#[test]
fn tracing_requires_local_support() {
    let code = if cfg!(target_os = "linux") {
        "disabled"
    } else {
        "unsupported_platform"
    };
    for verb in ["plan", "start", "status", "stop", "read"] {
        assert_eq!(
            output(invoke(&[verb, "--json"]).output().unwrap(), 1)["error"]["code"],
            json!(code)
        );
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
        path::PathBuf,
        process::Stdio,
        thread,
        time::Duration,
    };
    use tempfile::TempDir;
    const INSTANCE: &str = "ri_7946ced45017407cabb113734120fced";
    const OBS: &str = "obs_00000000000000000000000000000001_00000000000000000000000000000002";
    const PROCESS: &str = "pr_00000000000000000000000000000003";
    const VIEW: &str = "lv_00000000000000000000000000000004";
    const TRACE: &str = "tr_00000000000000000000000000000005";
    const MFA: &str = "GoodBase.Accounts.update_account_settings/2";
    const PLAN: &[&str] = &[
        "plan",
        "--observation",
        OBS,
        "--process",
        PROCESS,
        "--mfa",
        MFA,
    ];
    const START: &[&str] = &["start", "--observation", OBS, "--view", VIEW, "--mfa", MFA];
    const CURSOR: &str = "abc-1.xyz_2=";

    fn plan() -> Value {
        json!({"schema":"beam_trace.v1","backend":"otp_session","redaction":"metadata_only","capture":"call_arity",
        "observation_id":OBS,"runtime_id":INSTANCE,"epoch":"ep_00000000000000000000000000000001",
        "process_id":PROCESS,"view_id":null,"request_id":null,"duration_ms":5000,"max_events":100,
        "event_bytes":1024,"max_bytes":262144,"effective_max_events":100,"excluded":{},"mfas":[MFA],
        "definitions":[{"id":"d1","mfa":MFA,"code_id":"code_00000000000000000000000000000006",
        "source":{"kind":"definition","workspace":"verified","path":"app/apps/goodbase/lib/goodbase/accounts.ex","line":393}}],
        "gaps":[]})
    }

    fn live() -> Value {
        let mut d = plan();
        let status = json!({"trace_id":TRACE,"view_id":VIEW,"request_id":"req_42","state":"active","cleanup":"pending","coverage":"pending",
        "reason":null,"armed_at":"2026-12-13T16:00:01.000000Z","armed_mono_us":1000000,"deadline_mono_us":5999000,
        "cutoff_mono_us":null,"stopped_at":null,"disarmed_mono_us":null,"last_verified_mono_us":null,"peak_mailbox":null,
        "counts":{"by_definition":{"d1":1},"committed":1,"accepted":null,"known_dropped":0,"unknown_loss":true,"evicted":null}});
        d.as_object_mut()
            .unwrap()
            .extend(status.as_object().unwrap().clone());
        d
    }

    fn stopped() -> Value {
        let mut d = live();
        d["state"] = json!("stopped");
        d["reason"] = json!("requested");
        d["coverage"] = json!("complete_in_scope");
        d["cleanup"] = json!("confirmed");
        d["counts"]["accepted"] = json!(1);
        d["counts"]["unknown_loss"] = json!(false);
        d["cutoff_mono_us"] = json!(2000000);
        d["disarmed_mono_us"] = json!(2000100);
        d["last_verified_mono_us"] = json!(1999900);
        d["stopped_at"] = json!("2026-12-13T16:00:02.000100Z");
        d
    }

    fn page() -> Value {
        let mut d = stopped();
        d["coverage"] = json!("partial");
        d["reason"] = json!("sink_backpressure");
        d["counts"]["unknown_loss"] = json!(true);
        d["gaps"] = json!([
            {"dimension":"correlation","reason":"correlation_unavailable","first_mono_us":null,"last_mono_us":null},
            {"dimension":"capture","reason":"sink_backpressure","first_mono_us":1999900,"last_mono_us":2000000}]);
        d["events"] = json!([{"event_id":"ev_00000000000000000000000000000007","kind":"beam.call","phase":"point","evidence":"unlinked",
            "mono_us":1100000,"at":"2026-12-13T16:00:01.100000Z","overlap_span_id":null,"definition_id":"d1","trace_seq":1,"seq":"9007199254740993"}]);
        d["next_cursor"] = json!(CURSOR);
        d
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
            let path = socket_dir.join(format!("{}.sock", &INSTANCE[3..]));
            let listener = UnixListener::bind(&path).unwrap();
            fs::set_permissions(path, Permissions::from_mode(0o600)).unwrap();
            listener.set_nonblocking(true).unwrap();
            Self {
                root,
                socket_dir,
                listener,
                tree: format!("wt_{digest}"),
            }
        }

        fn exchange(
            &self,
            args: &[&str],
            json: bool,
            reply: impl FnOnce(&Value) -> Value,
        ) -> (Output, Value) {
            let mut cmd = invoke(args);
            if json {
                cmd.arg("--json");
            }
            let mut child = cmd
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
            let req: Value = serde_json::from_slice(&bytes).unwrap();
            let op = format!("trace.{}", args[0]);
            assert!(matches!(req["budget_ms"].as_u64(), Some(1..=1000)));
            assert_eq!(
                req,
                json!({"version":1,"worktree_id":self.tree,"runtime_id":INSTANCE,"operation":op,"params":req["params"],"budget_ms":req["budget_ms"]})
            );
            let mut envelope: Value =
                serde_json::from_str(include_str!("fixtures/wire/responses/scope_too_broad.json"))
                    .unwrap();
            envelope["operation"] = json!(op);
            envelope["worktree_id"] = json!(self.tree);
            let data = reply(&req["params"]);
            if data.get("code").is_some() {
                envelope["error"] = data;
            } else {
                envelope["ok"] = json!(true);
                envelope["error"] = Value::Null;
                if data["gaps"] == json!([]) {
                    envelope["coverage"]["complete"] = json!(true);
                } else {
                    envelope["coverage"]["gaps"] =
                        json!([{"section":"observation","code":"unavailable","count":null}]);
                }
                envelope["data"] = data;
            }
            let bytes = serde_json::to_vec(&envelope).unwrap();
            stream
                .write_all(&(bytes.len() as u32).to_be_bytes())
                .unwrap();
            stream.write_all(&bytes).unwrap();
            drop(stream);
            let result = child.wait_with_output().unwrap();
            assert_eq!(
                self.listener.accept().unwrap_err().kind(),
                ErrorKind::WouldBlock
            );
            (result, envelope)
        }
        fn exact(&self, args: &[&str], params: Value, data: Value) {
            let (out, expected) = self.exchange(args, true, |p| {
                assert_eq!(p, &params);
                data
            });
            assert_eq!(
                output(out, if expected["ok"] == true { 0 } else { 1 }),
                expected
            );
        }
        fn malformed(&self, args: &[&str], data: Value) {
            let (out, _) = self.exchange(args, true, |_| data);
            let result = output(out, 1);
            assert_eq!(result["error"]["code"], "protocol_error");
            assert!(result["data"].is_null());
        }
    }
    #[test]
    fn plans_repeatable_selectors_and_preserves_effective_limits() {
        let s = Server::new();
        let second = "Shop.Cart.empty?/0";
        let mut d = plan();
        d["max_events"] = json!(500);
        d["duration_ms"] = json!(15000);
        d["effective_max_events"] = json!(256);
        d["excluded"] = json!({"compiler":2});
        d["mfas"] = json!([MFA, second]);
        d["definitions"].as_array_mut().unwrap().push(json!({"id":"d2","mfa":second,"source":null,"code_id":"code_00000000000000000000000000000008"}));
        d["gaps"] = json!([{"dimension":"source","reason":"source_unavailable","first_mono_us":null,"last_mono_us":null}]);
        s.exact(&[PLAN,&["--module","GoodBase.Accounts","--mfa=Shop.Cart.empty?/0","--module=Shop.Cart","--max-events","500","--duration-ms=15000"]].concat(),
        json!({"observation_id":OBS,"process_id":PROCESS,"modules":["GoodBase.Accounts","Shop.Cart"],"mfas":[MFA,second],"duration_ms":15000,"max_events":500}),d);
    }

    #[test]
    fn exposes_generated_start_key_and_accepts_terminal_replay() {
        let s = Server::new();
        let start = || {
            let (out, expected) = s.exchange(START, true, |p| {
                let key = p["request_id"].as_str().unwrap();
                assert!(key.len() <= 64 && key.len() >= 32);
                assert_eq!(
                    p,
                    &json!({"view_id":VIEW,"observation_id":OBS,"mfas":[MFA],"request_id":key})
                );
                let mut d = live();
                d["request_id"] = json!(key);
                d
            });
            let result = output(out, 0);
            assert_eq!(result, expected);
            result["data"]["request_id"].clone()
        };
        let key = start();
        assert_ne!(key, start());
        let mut d = stopped();
        d["request_id"] = key.clone();
        s.exact(
            &[START, &["--request-id", key.as_str().unwrap()]].concat(),
            json!({"view_id":VIEW,"observation_id":OBS,"mfas":[MFA],"request_id":key}),
            d,
        );
    }

    #[test]
    fn reads_status_stops_and_resumes_partial_pages() {
        let s = Server::new();
        s.exact(&["status", TRACE], json!({"trace_id":TRACE}), live());
        s.exact(&["stop", TRACE], json!({"trace_id":TRACE}), stopped());
        s.exact(
            &["read", TRACE, "--limit=1"],
            json!({"trace_id":TRACE,"limit":1}),
            page(),
        );
        let mut last = page();
        last["events"] = json!([]);
        last["next_cursor"] = Value::Null;
        last["gaps"].as_array_mut().unwrap().remove(0);
        s.exact(
            &["read", TRACE, "--limit", "1", "--cursor", CURSOR],
            json!({"trace_id":TRACE,"limit":1,"cursor":CURSOR}),
            last,
        );
        let mut interrupted = live();
        for k in ["armed_at", "armed_mono_us", "deadline_mono_us"] {
            interrupted[k] = Value::Null;
        }
        interrupted["cleanup"] = json!("cleanup_unconfirmed");
        interrupted["state"] = json!("failed");
        interrupted["coverage"] = json!("unavailable");
        interrupted["reason"] = json!("owner_down");
        interrupted["gaps"] = json!([{"dimension":"capture","reason":"owner_down","first_mono_us":null,"last_mono_us":null}]);
        interrupted["counts"] = json!({"accepted":null,"committed":null,"evicted":null,"by_definition":null,"unknown_loss":true,"known_dropped":null});
        s.exact(&["status", TRACE], json!({"trace_id":TRACE}), interrupted);
    }

    #[test]
    fn overlap_is_an_optional_hint_only_for_complete_view_traces() {
        let s = Server::new();
        let args = ["read", TRACE];
        let span = "sp_00000000000000000000000000000019";
        let mut d = stopped();
        d["events"] = page()["events"].clone();
        d["next_cursor"] = Value::Null;
        d["events"][0]["overlap_span_id"] = json!(span);
        let (out, _) = s.exchange(&args, true, |_| d.clone());
        assert_eq!(output(out, 0)["data"], d);
        let (out, _) = s.exchange(&args, false, |_| d.clone());
        assert!(String::from_utf8(out.stdout).unwrap().contains(span));
        d["view_id"] = Value::Null;
        s.malformed(&args, d);
        let mut partial = page();
        partial["events"][0]["overlap_span_id"] = json!(span);
        s.malformed(&args, partial);
    }

    #[test]
    fn complete_response_does_not_claim_complete_capture() {
        let s = Server::new();
        let (out, _) = s.exchange(&["status", TRACE], false, |_| live());
        assert!(out.status.success() && out.stderr.is_empty());
        let text = String::from_utf8(out.stdout).unwrap();
        assert!(text.contains("response complete") && text.contains("coverage pending"));
        assert!(text.contains("req_42") && text.contains("active") && text.contains("null"));
    }

    #[test]
    fn projects_additions_and_shows_terminal_gaps_in_human_output() {
        let s = Server::new();
        let mut d = page();
        d["private"] = json!("private");
        d["definitions"][0]["source"]["text"] = json!("private");
        d["counts"]["args"] = json!("private");
        d["events"][0]["arguments"] = json!("private");
        d["gaps"][1]["error"] = json!("private");
        let args = ["read", TRACE];
        let (out, _) = s.exchange(&args, true, |_| d.clone());
        assert_eq!(output(out, 0)["data"], page());
        let (out, _) = s.exchange(&args, false, |_| d);
        assert!(out.status.success() && out.stderr.is_empty());
        let text = String::from_utf8(out.stdout).unwrap();
        assert!(!text.contains("private"));
        for value in [
            INSTANCE,
            TRACE,
            "partial",
            "sink_backpressure",
            "correlation_unavailable",
            "unknown_loss",
            MFA,
            "beam.call",
            CURSOR,
        ] {
            assert!(text.contains(value), "{text}");
        }
    }

    #[test]
    fn returns_denials_and_scope_diagnostics_without_retry() {
        let s = Server::new();
        s.exact(
            &["stop", TRACE],
            json!({"trace_id":TRACE}),
            json!({"code":"forbidden","message":"Runtime permission required.","retryable":false}),
        );
        s.exact(&["read",TRACE],json!({"trace_id":TRACE}),json!({"code":"history_evicted","message":"Part of the requested history has expired.","retryable":false}));
        let wire: Value =
            serde_json::from_str(include_str!("fixtures/wire/responses/scope_too_broad.json"))
                .unwrap();
        let args = [
            "plan",
            "--observation",
            OBS,
            "--process",
            PROCESS,
            "--module",
            "GoodBase.Accounts",
        ];
        s.exact(
            &args,
            json!({"observation_id":OBS,"process_id":PROCESS,"modules":["GoodBase.Accounts"]}),
            wire["error"].clone(),
        );
        let (out, _) = s.exchange(&args, false, |_| wire["error"].clone());
        let message = String::from_utf8(out.stderr).unwrap();
        assert_eq!(out.status.code(), Some(1));
        assert!(out.stdout.is_empty() && message.contains("41") && message.contains("16"));
        s.malformed(
            &args,
            json!({"code":"forbidden","message":"private","retryable":false}),
        );
    }

    #[test]
    fn rejects_malformed_inconsistent_and_misdirected_replies() {
        let s = Server::new();
        for (path, value) in [
            ("/runtime_id", json!("ri_00000000000000000000000000000000")),
            ("/trace_id", json!("tr_00000000000000000000000000000000")),
            ("/epoch", json!("ep_00000000000000000000000000000000")),
            (
                "/definitions/0/source/path",
                json!("app/apps/foo/lib/../private.ex"),
            ),
            ("/definitions/0/id", json!("d2")),
            ("/mfas/0", json!("Shop.foo/1")),
            ("/effective_max_events", json!(99)),
            ("/excluded", json!({"private":1})),
            ("/events/0/evidence", json!("linked")),
            ("/events/0/overlap_span_id", json!("private")),
            ("/events/0/at", json!("2026-12-13T15:00:00.123Z")),
            ("/events/0/seq", json!("01")),
            ("/events/0/definition_id", json!("d2")),
            ("/events/0/trace_seq", json!(0)),
            ("/counts/by_definition/d1", json!(2)),
            ("/counts/committed", Value::Null),
            ("/gaps/0/reason", json!("private")),
            ("/coverage", json!("complete_in_scope")),
            ("/cleanup", json!("pending")),
            ("/next_cursor", json!("private/")),
        ] {
            let mut d = page();
            *d.pointer_mut(path).unwrap() = value;
            s.malformed(&["read", TRACE], d);
        }
        let mut d = page();
        d.as_object_mut().unwrap().remove("next_cursor");
        s.malformed(&["read", TRACE], d);
        let mut d = page();
        let mut event = d["events"][0].clone();
        event["trace_seq"] = json!(2);
        d["events"].as_array_mut().unwrap().push(event);
        s.malformed(&["read", TRACE, "--limit=1"], d);
        let mut d = plan();
        d["mfas"][0] = json!("Other.call/0");
        d["definitions"][0]["mfa"] = json!("Other.call/0");
        s.malformed(PLAN, d);
        let mut d = plan();
        d["process_id"] = json!("pr_00000000000000000000000000000000");
        s.malformed(PLAN, d);
        s.malformed(&[START, &["--request-id=other"]].concat(), live());
    }

    #[test]
    fn rejects_invalid_arguments_before_selection() {
        let invalid = |args: &[&str]| {
            let out = invoke(args)
                .args(["--json", "--worktree=/missing-private"])
                .output()
                .unwrap();
            assert_eq!(
                output(out, 1)["error"]["code"],
                "invalid_request",
                "{args:?}"
            );
        };
        for args in [
            &["plan", "--observation", OBS, "--mfa", MFA][..],
            &["start", "--process", PROCESS, "--module", "Shop"],
            &["plan", "--observation", OBS, "--view", VIEW],
            &[
                "plan",
                "--observation",
                "obs_short",
                "--view",
                VIEW,
                "--mfa",
                MFA,
            ],
            &[
                "plan",
                "--observation",
                OBS,
                "--process",
                "<0.12.0>",
                "--mfa",
                MFA,
            ],
            &[
                "plan",
                "--observation",
                OBS,
                "--view",
                "lv_short",
                "--mfa",
                MFA,
            ],
            &["read", "tr_short"],
            &["stop"],
            &["status", TRACE, "--limit", "1"],
            &["read", TRACE, "--limit=101"],
            &["read", TRACE, "--limit=0"],
            &["read", TRACE, "--cursor", "private/"],
            &["stop", "--timeout-ms=100", TRACE],
            &["status", TRACE, TRACE],
        ] {
            invalid(args)
        }
        for extra in [
            &["--view", VIEW][..],
            &["--request-id", "abc"],
            &["--duration-ms", "99"],
            &["--duration-ms=15001"],
            &["--max-events=0"],
            &["--max-events=501"],
            &["--module", "Shop.*"],
            &["--module", "Shop..Foo"],
            &["--mfa", "Shop.foo/256"],
            &["--mfa", "Shop.foo/01"],
            &["--mfa", "Shop.Foo/1"],
            &["--mfa", "Shop.foo/*"],
            &["--module", "--timeout-ms=100", "Shop"],
            &["--raw"],
            &["--observation", OBS],
        ] {
            invalid(&[PLAN, extra].concat());
        }
        invalid(&[START, &["--request-id", &"a".repeat(65)]].concat());
        invalid(&[START, &["--module=A"; 16]].concat());
        let long = format!("--module={}", "A".repeat(256));
        invalid(&[START, &[long.as_str(); 15]].concat());
    }
}
