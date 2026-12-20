mod common;

use common::{serve, stock_cli};
use goodbase_cli::{
    APP,
    commands::{
        Method::{Get, Post},
        Resource, op, registry,
    },
    dispatch,
};
use std::process::Output;
use tempfile::TempDir;

const KEY: &str = "acme_sk_0123456789012345678901234567890123456789-_A";
const OAUTH: &str =
    "AbCd12345678AbCd12345678AbCd12345678AbCd12345678AbCd12345678AbCd12345678AbCd12345678Ef";
const RESULT: &str = r#"{"generation":"g7","data":{"points":10}}"#;

fn request(
    args: &[&str],
    token: &str,
    input: &str,
    status: u16,
    response: &str,
) -> (Output, String) {
    let (addr, server) = serve(status, "application/json", response);
    let out = stock_cli(
        &TempDir::new().unwrap(),
        args,
        &[
            ("URL", &format!("http://{addr}")),
            ("API_KEY", token),
            ("ACCOUNT", "alpha"),
        ],
        input,
    );
    let wire = server.join();
    assert!(
        wire.lines()
            .any(|line| line == format!("authorization: Bearer {token}")),
        "{wire}"
    );
    (out, wire)
}

fn success(out: &Output, body: &str) {
    assert!(out.status.success(), "{out:?}");
    assert_eq!(out.stdout, format!("{body}\n").as_bytes());
}

#[test]
fn discovery_preserves_filtered_pages_and_omits_account_defaults_for_keys() {
    let page = r#"{"data":[{"id":"acme.loyalty","generation":"g7","pages":[{"label":"Points","actions":[]}],"reads":["balance"],"actions":[],"operations":[]}]}"#;
    for args in [&["plugins", "--json"][..], &["plugins", "list", "--json"]] {
        let (out, wire) = request(args, KEY, "", 200, page);
        success(&out, page);
        assert!(wire.starts_with("GET /api/v1/plugins HTTP/1.1\r\n"));
        assert!(!wire.to_ascii_lowercase().contains("x-goodbase-account"));
    }
}

#[test]
fn read_encodes_each_segment_and_preserves_flat_query_and_generation() {
    let (out, wire) = request(
        &[
            "plugins",
            "read",
            "acme.loyalty",
            "lookup/a?#",
            "--query",
            "count=3&active=true&name=A%20B",
            "--account",
            "beta",
        ],
        OAUTH,
        "",
        200,
        RESULT,
    );
    assert!(wire.starts_with("GET /api/v1/plugins/acme%2Eloyalty/reads/lookup%2Fa%3F%23?count=3&active=true&name=A%20B HTTP/1.1\r\n"), "{wire}");
    assert!(
        wire.to_ascii_lowercase()
            .contains("x-goodbase-account: beta\r\n")
    );
    assert!(out.status.success());
    assert_eq!(
        serde_json::from_slice::<serde_json::Value>(&out.stdout).unwrap(),
        serde_json::from_str::<serde_json::Value>(RESULT).unwrap()
    );
}

#[test]
fn run_forwards_stdin_verbatim_and_keeps_the_result_envelope() {
    let action = r#"{"generation":"g7", "input":{"points":10}}"#;
    let (out, wire) = request(
        &["plugins", "run", "a/b", "adjust+1", "--body", "-", "--json"],
        KEY,
        action,
        200,
        RESULT,
    );
    success(&out, RESULT);
    assert!(wire.starts_with("POST /api/v1/plugins/a%2Fb/actions/adjust%2B1 HTTP/1.1\r\n"));
    assert!(!wire.to_ascii_lowercase().contains("x-goodbase-account"));
    assert!(wire.ends_with(&format!("\r\n\r\n{action}")));
}

#[test]
fn management_uses_the_oauth_account_and_preserves_revision_zero() {
    let state = r#"{"data":{"plugin_id":"acme.loyalty","revision":0,"enabled":false}}"#;
    let enable = r#"{"revision":0,"change":"enable","config":{"contract_id":"C","settings_version":1,"capabilities":["balance"],"settings":{},"secret_refs":{"key":{"replace":"sentinel"}}}}"#;
    for (args, route, input, response) in [
        (
            &["plugins", "installed", "--json"][..],
            "GET /api/v1/plugin-management",
            "",
            r#"{"data":[]}"#,
        ),
        (
            &["plugins", "inspect", "acme.loyalty", "--json"],
            "GET /api/v1/plugin-management/acme%2Eloyalty",
            "",
            state,
        ),
        (
            &["plugins", "update", "acme.loyalty", "--body", "-", "--json"],
            "PATCH /api/v1/plugin-management/acme%2Eloyalty",
            enable,
            r#"{"data":{"revision":1,"enabled":true}}"#,
        ),
    ] {
        let (out, wire) = request(args, OAUTH, input, 200, response);
        success(&out, response);
        assert!(out.stderr.is_empty());
        assert!(wire.starts_with(&format!("{route} HTTP/1.1\r\n")));
        assert!(
            wire.to_ascii_lowercase()
                .contains("x-goodbase-account: alpha\r\n")
        );
        assert!(wire.ends_with(&format!("\r\n\r\n{input}")));
    }
}

#[test]
fn disable_warns_on_stderr_without_polluting_json() {
    let disable = r#"{"revision":4,"change":"disable"}"#;
    let response = r#"{"data":{"revision":5,"enabled":false}}"#;
    let (out, wire) = request(
        &[
            "plugins",
            "update",
            "acme.loyalty",
            "--body",
            disable,
            "--json",
        ],
        OAUTH,
        "",
        200,
        response,
    );
    success(&out, response);
    assert!(wire.ends_with(disable));
    assert!(
        String::from_utf8_lossy(&out.stderr).contains("revision 4 retains configuration and data")
    );
}

#[test]
fn invalid_arguments_and_scope_fail_before_sending() {
    for (args, token, error) in [
        (
            &["plugins", "list", "--account", "beta"][..],
            KEY,
            "omit --account",
        ),
        (&["plugins", "installed"], KEY, "a person's sign-in"),
        (&["plugins", "inspect", "id"], OAUTH, "select an account"),
        (
            &["plugins", "read", "id", "op", "--body", "{}"],
            KEY,
            "Unknown option",
        ),
        (&["plugins", "run", "id", "op"], KEY, "--body is required"),
        (
            &["plugins", "update", "id", "--body", "-"],
            OAUTH,
            "not valid JSON",
        ),
    ] {
        let (addr, server) = serve(200, "application/json", "{}");
        let out = stock_cli(
            &TempDir::new().unwrap(),
            args,
            &[("URL", &format!("http://{addr}")), ("API_KEY", token)],
            "sentinel",
        );
        assert!(server.join().is_empty());
        assert_eq!(out.status.code(), Some(1));
        assert!(out.stdout.is_empty());
        let stderr = String::from_utf8_lossy(&out.stderr);
        assert!(stderr.contains(error), "{stderr}");
        assert!(!stderr.contains("sentinel"));
    }
}

#[test]
fn write_failures_preserve_status_and_field_errors() {
    let action = r#"{"generation":"old","input":{"value":"sentinel"}}"#;
    for (status, body, expected) in [
        (403, r#"{"errors":{"detail":"Forbidden"}}"#, "403 Forbidden"),
        (404, r#"{"errors":{"detail":"Not Found"}}"#, "404 Not Found"),
        (409, r#"{"errors":{"detail":"Conflict"}}"#, "409 Conflict"),
        (
            422,
            r#"{"errors":{"input":["invalid"]}}"#,
            "422 input: invalid",
        ),
        (
            503,
            r#"{"errors":{"detail":"Plugin unavailable"}}"#,
            "503 Plugin unavailable",
        ),
    ] {
        let (out, wire) = request(
            &["plugins", "run", "id", "op", "--body", "-", "--json"],
            OAUTH,
            action,
            status,
            body,
        );
        assert!(wire.ends_with(action));
        assert_eq!(out.status.code(), Some(1));
        assert!(out.stdout.is_empty());
        assert_eq!(out.stderr, format!("Error: {expected}\n").as_bytes());
    }
}

#[test]
fn a_lost_response_never_replays_an_action_or_management_change() {
    use std::{
        io::{ErrorKind, Read},
        net::TcpListener,
        thread,
        time::Duration,
    };

    for (args, body) in [
        (
            &["plugins", "run", "id", "op", "--body", "-"][..],
            r#"{"generation":"g7","input":{}}"#,
        ),
        (
            &["plugins", "update", "id", "--body", "-"],
            r#"{"revision":4,"change":"disable"}"#,
        ),
    ] {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        listener.set_nonblocking(true).unwrap();
        let url = format!("http://{}", listener.local_addr().unwrap());
        let child = thread::spawn(move || {
            stock_cli(
                &TempDir::new().unwrap(),
                args,
                &[
                    ("URL", &url),
                    ("API_KEY", OAUTH),
                    ("ACCOUNT", "alpha"),
                    ("TIMEOUT", "2"),
                ],
                body,
            )
        });
        let mut requests = 0;
        loop {
            match listener.accept() {
                Ok((mut stream, _)) => {
                    requests += 1;
                    stream.set_nonblocking(false).unwrap();
                    stream
                        .set_read_timeout(Some(Duration::from_secs(2)))
                        .unwrap();
                    let mut wire = Vec::new();
                    let mut buf = [0; 4096];
                    while !wire.ends_with(body.as_bytes()) {
                        let n = stream.read(&mut buf).unwrap();
                        assert_ne!(n, 0);
                        wire.extend_from_slice(&buf[..n]);
                    }
                }
                Err(e) if e.kind() == ErrorKind::WouldBlock => {
                    if child.is_finished() {
                        break;
                    }
                    thread::sleep(Duration::from_millis(5));
                }
                Err(e) => panic!("{e}"),
            }
        }
        let out = child.join().unwrap();
        assert_eq!(requests, 1);
        assert_eq!(out.status.code(), Some(1));
        assert!(out.stdout.is_empty());
    }
}

const INVENTORY: &str =
    include_str!("../../../app/apps/goodbase_web/test/fixtures/plugins/management.json");

#[test]
fn inventory_distinguishes_host_management_from_revision_zero() {
    let (out, _) = request(&["plugins", "installed"], OAUTH, "", 200, INVENTORY);
    assert!(out.status.success());
    let display = String::from_utf8(out.stdout).unwrap();
    let row = |id: &str| {
        display
            .lines()
            .find(|line| line.starts_with(id))
            .unwrap()
            .split_whitespace()
            .collect::<Vec<_>>()
    };
    assert_eq!(
        row("acme.host"),
        ["acme.host", "ready", "host-managed", "-", "-"]
    );
    assert_eq!(
        row("acme.account"),
        ["acme.account", "disabled", "account", "0", "enable"]
    );
    let (out, _) = request(
        &["plugins", "installed", "--json"],
        OAUTH,
        "",
        200,
        INVENTORY,
    );
    success(&out, INVENTORY.trim_end());
}

const BINDINGS: &[(&str, &str)] = &[("account", "nativeAccount"), ("update", "nativeUpdate")];

const NATIVE: &[Resource] = &[Resource {
    name: "native",
    summary: "Native account",
    default: "account",
    help: "{bin} native account|update",
    operations: &[
        op("account", Get, "/native").plugin_member(),
        op("update", Post, "/native").plugin_member(),
    ],
}];

#[test]
fn native_commands_follow_the_compiled_contract_and_keep_declarative_discovery() {
    for (snapshot, pages, included) in [
        (
            include_str!(
                "../../../app/apps/goodbase_web/test/fixtures/native_plugin/included-openapi.json"
            ),
            include_str!(
                "../../../app/apps/goodbase_web/test/fixtures/native_plugin/included-pages.json"
            ),
            true,
        ),
        (
            include_str!(
                "../../../app/apps/goodbase_web/test/fixtures/native_plugin/excluded-openapi.json"
            ),
            include_str!(
                "../../../app/apps/goodbase_web/test/fixtures/native_plugin/excluded-pages.json"
            ),
            false,
        ),
    ] {
        let spec: serde_json::Value = serde_json::from_str(snapshot).unwrap();
        let installed = NATIVE[0].plugin_installed(&spec, BINDINGS);
        assert_eq!(installed, included);
        let commands = registry(APP, if installed { NATIVE } else { &[] }).collect::<Vec<_>>();
        let native = commands.iter().find(|r| r.name == "native");
        for (name, id, method) in [
            ("account", "nativeAccount", "get"),
            ("update", "nativeUpdate", "post"),
        ] {
            let operation = native.and_then(|r| r.operation(name));
            let contract = &spec["paths"]["/api/v1/native"][method];
            assert_eq!(operation.is_some(), contract["operationId"] == id);
            if let Some(operation) = operation {
                assert_eq!(operation.method.as_str().to_lowercase(), method);
                assert_eq!(operation.path, "/native");
                assert!(operation.accepts("--account"));
            }
        }
        let plugins = commands.iter().find(|r| r.name == "plugins").unwrap();
        for name in ["list", "read", "run"] {
            assert!(plugins.operation(name).is_some());
        }
        let (out, _) = request(&["plugins", "list", "--json"], OAUTH, "", 200, pages);
        success(&out, pages.trim_end());
    }
}

#[test]
fn native_dispatch_uses_the_current_account() {
    if let Ok(name) = std::env::var("PLUGIN_TEST_COMMAND") {
        let result = dispatch(&NATIVE[0], &[name, "--json".into()]).unwrap();
        assert_eq!(result, b"{\"account_id\":\"alpha\"}\n");
        return;
    }
    for (name, method, token) in [("account", "GET", KEY), ("update", "POST", OAUTH)] {
        let (addr, server) = serve(200, "application/json", r#"{"account_id":"alpha"}"#);
        let home = TempDir::new().unwrap();
        let out = std::process::Command::new(std::env::current_exe().unwrap())
            .args(["--exact", "native_dispatch_uses_the_current_account"])
            .env_clear()
            .env("HOME", home.path())
            .env("PLUGIN_TEST_COMMAND", name)
            .env(common::var("URL"), format!("http://{addr}"))
            .env(common::var("API_KEY"), token)
            .env(common::var("ACCOUNT"), "alpha")
            .output()
            .unwrap();
        let wire = server.join();
        assert!(out.status.success(), "{out:?}");
        assert!(wire.starts_with(&format!("{method} /api/v1/native HTTP/1.1")));
        assert!(wire.contains(&format!("authorization: Bearer {token}")));
        assert_eq!(
            wire.to_lowercase().contains("x-goodbase-account: alpha"),
            token == OAUTH
        );
    }
}

#[test]
fn partial_or_rescoped_contract_does_not_register_the_native_resource() {
    let mut spec: serde_json::Value = serde_json::from_str(include_str!(
        "../../../app/apps/goodbase_web/test/fixtures/native_plugin/included-openapi.json"
    ))
    .unwrap();
    let path = "/api/v1/native";
    for (key, changed) in [
        ("operationId", serde_json::json!("otherUpdate")),
        (
            "x-access",
            serde_json::json!({"scope":"api:read","permission":"plugins:manage"}),
        ),
        ("x-access", serde_json::Value::Null),
    ] {
        let mut altered = spec.clone();
        altered["paths"][path]["post"][key] = changed;
        assert!(!NATIVE[0].plugin_installed(&altered, BINDINGS), "{key}");
    }
    spec["paths"][path]["post"]["x-access"]["user_scoped"] = true.into();
    assert!(!NATIVE[0].plugin_installed(&spec, BINDINGS));
    spec["paths"][path].as_object_mut().unwrap().remove("post");
    assert!(!NATIVE[0].plugin_installed(&spec, BINDINGS));
}
