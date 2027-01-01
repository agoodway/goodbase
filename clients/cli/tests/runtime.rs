mod common;

use serde_json::Value;
use std::process::{Command, Output};

fn runtime(args: &[&str]) -> Output {
    let outside = tempfile::tempdir().unwrap();
    Command::new(common::stock_binary())
        .current_dir(outside.path())
        .env_clear()
        .env(common::var("TIMEOUT"), "invalid")
        .env(common::var("CONFIG"), "private-config")
        .env(common::var("API_KEY"), "private-key")
        .env(common::var("URL"), "invalid-url")
        .arg("runtime")
        .args(args)
        .output()
        .unwrap()
}

fn failure(args: &[&str], expected: i32) -> Value {
    let out = runtime(args);
    assert_eq!(out.status.code(), Some(expected), "{args:?}");
    assert!(out.stderr.is_empty(), "{:?}", out.stderr);
    let text = String::from_utf8(out.stdout).unwrap();
    assert!(text.ends_with('\n') && text.lines().count() == 1, "{text}");
    assert!(!text.contains("private"), "{text}");
    let result: Value = serde_json::from_str(&text).unwrap();
    assert_eq!(result["version"], 1);
    assert_eq!(result["ok"], false);
    assert_eq!(result["coverage"]["complete"], false);
    assert_eq!(result["error"]["retryable"], false);
    for field in ["runtime_id", "worktree_id", "data"] {
        assert!(result.get(field).unwrap().is_null());
    }
    let time = result["captured_at"].as_str().unwrap();
    assert!(time.ends_with('Z') && time.len() == 24);
    assert!(result["duration_ms"].is_u64());
    result
}

#[test]
fn help_and_human_errors_ignore_http_configuration() {
    let help = runtime(&["--env", "private", "--help"]);
    assert!(help.status.success() && help.stderr.is_empty());
    let text = String::from_utf8(help.stdout).unwrap();
    assert!(text.starts_with(&common::fill("{bin} runtime")));
    assert!(text.contains("discover"));
    let out = runtime(&[]);
    assert_eq!(out.status.code(), Some(1));
    assert!(out.stdout.is_empty());
    let error = String::from_utf8(out.stderr).unwrap();
    assert!(error.contains("unavailable") || error.contains("Linux") || error.contains("checkout"));
}

#[test]
fn unavailable_commands_never_report_success_or_simulate_discovery() {
    for (args, operation) in [
        (&["--json"][..], "discover"),
        (
            &[
                "discover",
                "--target=local",
                "--timeout-ms",
                "100",
                "--json",
            ],
            "discover",
        ),
        (
            &[
                "overview",
                "--instance",
                "ri_7946ced45017407cabb113734120fced",
                "--json",
            ],
            "overview",
        ),
        (&["observe", "status", "--json"], "observe.status"),
        (
            &[
                "diagnose",
                "--observation",
                "obs_00000000000000000000000000000001_00000000000000000000000000000003",
                "--json",
            ],
            "diagnose",
        ),
        (
            &[
                "trace",
                "status",
                "tr_7946ced45017407cabb113734120fced",
                "--json",
            ],
            "trace.status",
        ),
        (
            &[
                "nodes",
                "--production",
                "--env",
                "prod",
                "--deployment",
                "shop",
                "--reason",
                "incident",
                "--json",
            ],
            "nodes",
        ),
    ] {
        let reply = failure(args, 1);
        assert_eq!(reply["operation"], operation);
        assert_eq!(
            reply["error"]["code"],
            if cfg!(all(target_os = "linux", feature = "runtime-local"))
                && matches!(
                    operation,
                    "discover" | "overview" | "observe.status" | "diagnose" | "trace.status"
                )
            {
                "invalid_worktree"
            } else if operation == "nodes" {
                "configuration"
            } else if cfg!(target_os = "linux") {
                "disabled"
            } else {
                "unsupported_platform"
            }
        );
    }
}

#[test]
fn invalid_requests_are_static_json_errors_without_fallback() {
    for args in [
        &["private-verb", "--json"][..],
        &["--json", "overview"],
        &["--json", "--json"],
        &["discover", "--target", "production", "--json"],
        &["discover", "--worktree", "--json"],
        &["health", "--instance=ri_short", "--json"],
        &["overview", "--timeout-ms=99", "--json"],
        &["overview", "--timeout-ms", "5001", "--json"],
        &["--target=local", "--target", "local", "--json"],
        &["--header", "private", "--json"],
        &["--config=private", "--json"],
        &["--env", "prod", "--json"],
        &["nodes", "--json"],
        &["nodes", "--target=local", "--production", "--json"],
        &["health", "--production", "--json"],
        &["--private", "--json"],
    ] {
        let reply = failure(args, 1);
        assert_eq!(reply["error"]["code"], "invalid_request", "{args:?}");
    }
}

#[test]
fn verification_distinguishes_invalid_invocation_and_unavailable_evaluator() {
    let invalid = failure(&["verify", "private", "--json"], 2);
    assert_eq!(invalid["status"], "invalid");
    assert_eq!(invalid["exit_code"], 2);
    let unavailable = failure(
        &[
            "verify", "assert", "--run", "private", "--policy", "private", "--json",
        ],
        4,
    );
    assert_eq!(unavailable["coverage"]["scope"], "offline");
    assert_eq!(unavailable["status"], "error");
    assert_eq!(unavailable["exit_code"], 4);
}

#[test]
fn production_validation_stays_in_the_selected_profile() {
    for (verb, scope) in [
        ("nodes", "production_directory"),
        ("observations", "production_node"),
        ("observation", "production_node"),
        ("incidents", "production_incident"),
        ("incident", "production_incident"),
        ("operation-examples", "production_incident"),
    ] {
        for flag in ["--target=local", "--account=private", "--production"] {
            let reply = failure(&[verb, flag, "--json"], 1);
            assert_eq!(reply["profile"], "production");
            assert_eq!(reply["operation"], verb.replace('-', "_"));
            assert_eq!(reply["coverage"]["scope"], scope);
            assert_eq!(reply["error"]["code"], "invalid_request");
        }
    }
}
