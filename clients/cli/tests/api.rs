mod common;
use common::{fill, serve, serve_with, stock_cli as cli};
use std::process::Output;
use tempfile::TempDir;

const JSON: &str = "application/json";
const ME: &str = r#"{"data":{"user":{"id":"u1","email":"user@example.com"},"service_account":null,"principal_kind":"user","account":{"id":"a1","name":"Acme Corp","slug":"acme-corp"},"credential":{"kind":"human_oauth","id":"g1","grant_id":"g1","name":"Goodbase CLI","scopes":["api:read","api:write"],"expires_at":"2026-12-20T04:00:00Z"},"owner":true,"permissions":["files:view","members:view"]}}"#;

/// Runs the CLI against a server giving one response, with the URL and key
/// in the environment variables. Returns the output and the raw request.
fn run(args: &[&str], status: u16, content_type: &str, body: &str) -> (Output, String) {
    let (address, server) = serve(status, content_type, body);
    let url = format!("http://{address}/");
    let vars = [("URL", url.as_str()), ("API_KEY", "sk_fixture")];
    let out = cli(&TempDir::new().unwrap(), args, &vars, "");
    (out, server.join())
}
fn stdout(out: &Output) -> String {
    String::from_utf8_lossy(&out.stdout).into_owned()
}
fn stderr(out: &Output) -> String {
    String::from_utf8_lossy(&out.stderr).into_owned()
}

#[test]
fn me_sends_the_key_and_prints_the_view() {
    let (out, request) = run(&["me"], 200, JSON, ME);
    assert!(
        request.starts_with("GET /api/v1/me HTTP/1.1\r\n"),
        "{request}"
    );
    let headers = request.to_lowercase();
    assert!(
        headers.contains("authorization: bearer sk_fixture\r\n"),
        "{request}"
    );
    assert!(
        headers.contains("accept: application/json\r\n"),
        "{request}"
    );
    let agent = format!(
        "user-agent: {}/{}\r\n",
        common::NAME,
        env!("CARGO_PKG_VERSION")
    );
    assert!(headers.contains(&agent), "{request}");
    assert_eq!(
        stdout(&out),
        "\
Principal:   user
User:        user@example.com
Account:     Acme Corp (acme-corp)
Credential:  Goodbase CLI
Kind:        human_oauth
Grant ID:    g1
Scopes:      api:read, api:write
Expires:     2026-12-20T04:00:00Z
Owner:       yes
Permissions: files:view, members:view
"
    );
    assert!(out.status.success());
}

#[test]
fn me_json_prints_the_body_unchanged() {
    let (out, _) = run(&["me", "--json"], 200, JSON, ME);
    assert_eq!(stdout(&out), format!("{ME}\n"));
}

#[test]
fn me_shows_a_service_account_and_copes_with_missing_fields() {
    let body = r#"{"data":{"principal_kind":"service_account","user":null,"service_account":{"name":"Export"},"credential":{"kind":"api_key","grant_id":null,"name":"ci","scopes":["api:read"],"expires_at":"2027-01-01T00:00:00Z"},"owner":false,"permissions":[]}}"#;
    let (out, _) = run(&["me", "get"], 200, JSON, body);
    assert_eq!(
        stdout(&out),
        "\
Principal:       service_account
Service account: Export
Account:         - (-)
Credential:      ci
Kind:            api_key
Scopes:          api:read
Expires:         2027-01-01T00:00:00Z
Owner:           no
Permissions:     -
"
    );
}

#[test]
fn an_error_detail_is_printed_with_its_status() {
    let body = r#"{"errors":{"detail":"Unauthorized - valid credential required"}}"#;
    let (out, _) = run(&["me"], 401, JSON, body);
    assert_eq!(out.status.code(), Some(1));
    assert_eq!(
        stderr(&out),
        "Error: 401 Unauthorized - valid credential required\n"
    );
    assert!(out.stdout.is_empty());
}

#[test]
fn validation_errors_list_each_field() {
    let body = r#"{"errors":{"name":["can't be blank"],"size":["is invalid","is too big"]}}"#;
    let args = ["api", "POST", "/widgets", "--body", "{}"];
    let (out, _) = run(&args, 422, JSON, body);
    assert_eq!(out.status.code(), Some(1));
    assert_eq!(
        stderr(&out),
        "Error: 422 name: can't be blank; size: is invalid, is too big\n"
    );
}

#[test]
fn a_non_json_error_prints_only_the_status() {
    let (out, _) = run(
        &["me"],
        502,
        "text/html",
        "<html><body>Bad Gateway</body></html>",
    );
    assert_eq!(out.status.code(), Some(1));
    assert_eq!(stderr(&out), "Error: 502\n");
    assert!(out.stdout.is_empty());
}

#[test]
fn a_key_that_cannot_be_sent_is_not_echoed() {
    // A line break inside the key makes the header invalid.
    let vars = [
        ("URL", "http://127.0.0.1:1"),
        ("API_KEY", "sk_secret\nvalue"),
    ];
    let out = cli(&TempDir::new().unwrap(), &["me"], &vars, "");
    assert_eq!(out.status.code(), Some(1));
    assert_eq!(
        stderr(&out),
        "Error: the API key has characters that cannot be sent. Check it for line breaks.\n"
    );
    assert!(!stdout(&out).contains("sk_secret"));
}

#[test]
fn a_redirect_is_reported_and_never_followed() {
    // Following one would drop the key and turn a write into a read.
    let headers = "Location: https://elsewhere.example/api/v1/widgets\r\n";
    let (address, server) = serve_with(302, headers, "");
    let url = format!("http://{address}");
    let vars = [("URL", url.as_str()), ("API_KEY", "sk_fixture")];
    let args = ["api", "POST", "/widgets", "--body", "{}"];
    let out = cli(&TempDir::new().unwrap(), &args, &vars, "");
    assert!(server.join().starts_with("POST /api/v1/widgets "));
    assert_eq!(out.status.code(), Some(1));
    assert_eq!(
        stderr(&out),
        "Error: 302 redirected to https://elsewhere.example/api/v1/widgets. Check the base URL.\n"
    );
    assert!(out.stdout.is_empty());
}

#[test]
fn an_invalid_body_reaches_no_server() {
    let (address, server) = serve(200, JSON, "{}");
    let url = format!("http://{address}");
    let vars = [("URL", url.as_str()), ("API_KEY", "sk_fixture")];
    let args = ["api", "POST", "/widgets", "--body", "{nope"];
    let out = cli(&TempDir::new().unwrap(), &args, &vars, "");
    assert!(stderr(&out).starts_with("Error: --body is not valid JSON:"));
    assert_eq!(server.join(), "");
}

#[test]
fn openapi_needs_no_key_and_sends_none() {
    // A key that is configured is still not sent to a public endpoint.
    for key in [None, Some("sk_x")] {
        let (address, server) = serve(200, JSON, r#"{"openapi":"3.0.0"}"#);
        let url = format!("http://{address}");
        let mut vars = vec![("URL", url.as_str())];
        vars.extend(key.map(|key| ("API_KEY", key)));
        let out = cli(&TempDir::new().unwrap(), &["openapi"], &vars, "");
        let request = server.join();
        assert!(out.status.success(), "{}", stderr(&out));
        assert!(
            request.starts_with("GET /api/v1/openapi HTTP/1.1\r\n"),
            "{request}"
        );
        assert!(
            !request.to_lowercase().contains("authorization"),
            "{request}"
        );
        assert_eq!(stdout(&out), "{\n  \"openapi\": \"3.0.0\"\n}\n");
    }
}

#[test]
fn me_without_a_key_fails_before_any_request() {
    let (address, server) = serve(200, JSON, ME);
    let url = format!("http://{address}");
    let out = cli(&TempDir::new().unwrap(), &["me"], &[("URL", &url)], "");
    assert_eq!(out.status.code(), Some(1));
    assert_eq!(
        stderr(&out),
        fill(
            "Error: not signed in. Run '{bin} login', or set an API key with '{bin} configure --env <name> --url {url} --api-key <key>' or {PREFIX}_API_KEY.\n"
        )
        .replace("{url}", &url)
    );
    assert_eq!(server.join(), "");
}

#[test]
fn nothing_configured_names_configure_and_the_variable() {
    let out = cli(&TempDir::new().unwrap(), &["me"], &[], "");
    assert_eq!(out.status.code(), Some(1));
    assert_eq!(
        stderr(&out),
        fill("Error: no base URL configured. Run '{bin} configure' or set {PREFIX}_URL.\n")
    );
}

#[test]
fn api_sends_method_path_query_and_body_and_prints_the_response_unchanged() {
    let args = [
        "api",
        "post",
        "/widgets",
        "--query",
        "a=1",
        "--body",
        r#"{"name":"x"}"#,
    ];
    let (out, request) = run(&args, 201, JSON, r#"{"data":{"id":1}}"#);
    assert!(
        request.starts_with("POST /api/v1/widgets?a=1 HTTP/1.1\r\n"),
        "{request}"
    );
    assert!(
        request
            .to_lowercase()
            .contains("content-type: application/json\r\n")
    );
    assert!(request.ends_with(r#"{"name":"x"}"#), "{request}");
    assert_eq!(stdout(&out), "{\"data\":{\"id\":1}}\n");
    assert!(out.status.success());
}

#[test]
fn a_bodyless_write_sends_an_empty_body_and_an_empty_response_prints_nothing() {
    let (out, request) = run(&["api", "DELETE", "/widgets/1"], 204, JSON, "");
    assert!(
        request.starts_with("DELETE /api/v1/widgets/1 HTTP/1.1\r\n"),
        "{request}"
    );
    assert!(out.status.success());
    assert!(out.stdout.is_empty());
    let (_, request) = run(&["api", "POST", "/widgets/1/run"], 200, JSON, "{}");
    assert!(
        request.to_lowercase().contains("content-length: 0\r\n"),
        "{request}"
    );
}

#[test]
fn a_stored_environment_is_used_and_env_selects_another() {
    let h = TempDir::new().unwrap();
    let (address, server) = serve(200, JSON, ME);
    let url = format!("http://{address}");
    let a = [
        "configure",
        "--env",
        "a",
        "--url",
        "http://127.0.0.1:1",
        "--api-key",
        "sk_a",
    ];
    assert!(cli(&h, &a, &[], "").status.success());
    let b = [
        "configure",
        "--env",
        "b",
        "--url",
        &url,
        "--api-key",
        "sk_b",
    ];
    assert!(cli(&h, &b, &[], "").status.success());
    let out = cli(&h, &["me", "--env", "b"], &[], "");
    assert!(out.status.success(), "{}", stderr(&out));
    assert!(
        server
            .join()
            .to_lowercase()
            .contains("authorization: bearer sk_b\r\n")
    );
    let out = cli(&h, &["me", "--env", "nope"], &[], "");
    assert_eq!(stderr(&out), "Error: no environment 'nope' found.\n");
}

#[test]
fn a_variable_overrides_the_stored_key() {
    let h = TempDir::new().unwrap();
    let (address, server) = serve(200, JSON, ME);
    let url = format!("http://{address}");
    let args = ["configure", "--url", &url, "--api-key", "sk_stored"];
    assert!(cli(&h, &args, &[], "").status.success());
    let out = cli(&h, &["me"], &[("API_KEY", "sk_var")], "");
    assert!(out.status.success(), "{}", stderr(&out));
    assert!(
        server
            .join()
            .to_lowercase()
            .contains("authorization: bearer sk_var\r\n")
    );
}

#[test]
fn an_unreachable_server_reports_the_url() {
    let vars = [
        ("URL", "http://127.0.0.1:1"),
        ("API_KEY", "sk_secret_value"),
    ];
    let out = cli(&TempDir::new().unwrap(), &["me"], &vars, "");
    assert_eq!(out.status.code(), Some(1));
    let error = stderr(&out);
    assert!(
        error.starts_with("Error: request to http://127.0.0.1:1 failed:"),
        "{error}"
    );
    assert!(!error.contains("sk_secret_value"));
}

#[test]
fn unknown_options_and_subcommands_are_rejected_before_any_request() {
    let h = TempDir::new().unwrap();
    for (args, start) in [
        (vec!["me", "--typo"], "Error: Unknown option: --typo"),
        (
            vec!["me", "--query", "a=1"],
            "Error: Unknown option: --query",
        ),
        (
            vec!["me", "nope"],
            "Error: Unknown me subcommand: nope. Run '{bin} help me'",
        ),
        (
            vec!["me", "get", "extra"],
            "Error: Unexpected argument: extra",
        ),
        (
            vec!["api", "GET", "/me", "extra"],
            "Error: Unexpected argument: extra",
        ),
        (
            vec!["api", "GET", "/me", "--typo", "x"],
            "Error: Unknown option: --typo",
        ),
    ] {
        let out = cli(&h, &args, &[], "");
        assert_eq!(out.status.code(), Some(1));
        assert!(
            stderr(&out).starts_with(&fill(start)),
            "{args:?}: {}",
            stderr(&out)
        );
    }
}

#[test]
fn a_path_or_query_that_is_not_a_valid_url_says_how_to_fix_it() {
    let vars = [("URL", "http://127.0.0.1:1"), ("API_KEY", "sk_fixture")];
    for args in [
        vec!["api", "GET", "/widgets", "--query", "q=hello world"],
        vec!["api", "GET", "/wid gets"],
    ] {
        let out = cli(&TempDir::new().unwrap(), &args, &vars, "");
        assert_eq!(out.status.code(), Some(1));
        let error = stderr(&out);
        assert!(
            error.starts_with("Error: the request URL is not valid: http://127.0.0.1:1/api/v1/wid"),
            "{error}"
        );
        assert!(
            error
                .ends_with("Percent-encode spaces and special characters in the path and query.\n"),
            "{error}"
        );
    }
}

#[test]
fn with_both_variables_the_config_file_is_never_read() {
    let h = TempDir::new().unwrap();
    std::fs::write(h.path().join(common::config_file()), "{ not json").unwrap();
    let (address, server) = serve(200, JSON, ME);
    let url = format!("http://{address}");
    let vars = [("URL", url.as_str()), ("API_KEY", "sk_fixture")];
    let out = cli(&h, &["me"], &vars, "");
    assert!(out.status.success(), "{}", stderr(&out));
    assert!(server.join().starts_with("GET /api/v1/me "));
    // Naming an environment still needs the file.
    let out = cli(&h, &["me", "--env", "dev"], &vars, "");
    assert!(stderr(&out).contains("could not parse"), "{}", stderr(&out));
}

#[test]
fn with_both_variables_no_home_directory_is_needed() {
    let (address, server) = serve(200, JSON, ME);
    let out = std::process::Command::new(common::stock_binary())
        .arg("me")
        .env_remove("HOME")
        .env_remove("USERPROFILE")
        .env("NO_PROXY", "127.0.0.1")
        .env(common::var("URL"), format!("http://{address}"))
        .env(common::var("API_KEY"), "sk_fixture")
        .output()
        .unwrap();
    assert!(out.status.success(), "{}", stderr(&out));
    assert!(server.join().starts_with("GET /api/v1/me "));
}

#[test]
fn an_id_starting_with_a_dash_goes_after_a_double_dash() {
    let (out, request) = run(&["api", "GET", "--", "/widgets/-5"], 200, JSON, "{}");
    assert!(out.status.success(), "{}", stderr(&out));
    assert!(request.starts_with("GET /api/v1/widgets/-5 "), "{request}");
}

const NOTIFICATIONS: &str = r#"{"data":[{"id":"n2","kind":"members:joined","kind_label":"Someone joined the account","title":"bo@example.com joined Acme","read_at":null,"inserted_at":"2026-12-08T10:00:00Z"},{"id":"n1","kind":"members:added","kind_label":"You were added to an account","title":"You were added to Acme","read_at":"2026-12-08T09:30:00Z","inserted_at":"2026-12-08T09:00:00Z"}],"next_after":"n1"}"#;

#[test]
fn notifications_list_sends_the_query_and_prints_a_table() {
    let args = ["notifications", "--query", "unread=true&limit=2"];
    let (out, request) = run(&args, 200, JSON, NOTIFICATIONS);
    assert!(
        request.starts_with("GET /api/v1/me/notifications?unread=true&limit=2 HTTP/1.1\r\n"),
        "{request}"
    );
    assert_eq!(
        stdout(&out),
        "   TIME                  KIND            TITLE
*  2026-12-08T10:00:00Z  members:joined  bo@example.com joined Acme
   2026-12-08T09:00:00Z  members:added   You were added to Acme

More: --query 'after=n1'
"
    );
    assert!(out.status.success());
}

#[test]
fn notifications_list_says_when_there_are_none() {
    let (out, _) = run(
        &["notifications", "list"],
        200,
        JSON,
        r#"{"data":[],"next_after":null}"#,
    );
    assert_eq!(stdout(&out), "No notifications.\n");
}

#[test]
fn notifications_read_posts_the_body() {
    let args = ["notifications", "read", "--body", r#"{"all":true}"#];
    let (out, request) = run(&args, 200, JSON, r#"{"data":{"read_count":3}}"#);
    assert!(
        request.starts_with("POST /api/v1/me/notifications/read HTTP/1.1\r\n"),
        "{request}"
    );
    assert!(request.ends_with(r#"{"all":true}"#), "{request}");
    assert!(
        stdout(&out).contains("\"read_count\": 3"),
        "{}",
        stdout(&out)
    );
}

#[test]
fn push_devices_register_from_stdin_and_delete_without_an_account() {
    let body = format!(r#"{{"token":"{}"}}"#, "ab".repeat(32));
    let id = "01950000-0000-7000-8000-000000000001";
    for (method, args, input) in [
        (
            "PUT",
            &["push-devices", "register", id, "--body", "-"][..],
            body.as_str(),
        ),
        ("DELETE", &["push-devices", "delete", id][..], ""),
    ] {
        let (address, server) = serve(204, JSON, "");
        let url = format!("http://{address}");
        let vars = [
            ("URL", url.as_str()),
            ("API_KEY", "oauth_fixture"),
            ("ACCOUNT", "acme"),
        ];
        let out = cli(&TempDir::new().unwrap(), args, &vars, input);
        let request = server.join();
        assert!(out.status.success());
        assert!(out.stdout.is_empty() && out.stderr.is_empty());
        let (headers, payload) = request.split_once("\r\n\r\n").unwrap();
        assert!(headers.starts_with(&format!("{method} /api/v1/me/push-devices/{id} HTTP/1.1")));
        let headers = headers.to_lowercase();
        assert!(headers.contains("authorization: bearer oauth_fixture"));
        assert!(!headers.contains("x-goodbase-account:"));
        assert_eq!(payload, input);
    }
}

#[test]
fn push_devices_never_print_a_token_echoed_by_the_server() {
    let input = r#"{"token":"aabbccdd"}"#;
    for (status, response) in [(200, input), (422, r#"{"errors":{"detail":"aabbccdd"}}"#)] {
        let (address, server) = serve(status, JSON, response);
        let url = format!("http://{address}");
        let vars = [("URL", url.as_str()), ("API_KEY", "oauth_fixture")];
        let args = ["push-devices", "register", "phone", "--body", "-", "--json"];
        let out = cli(&TempDir::new().unwrap(), &args, &vars, input);
        assert!(server.join().ends_with(input));
        assert_eq!(out.status.code(), Some(1));
        assert!(out.stdout.is_empty());
        assert!(!stderr(&out).contains("aabbccdd"));
        if status == 422 {
            assert!(stderr(&out).contains("422"));
        }
    }
}

#[test]
fn notification_kinds_prints_who_may_receive_each() {
    let body = r#"{"data":[{"name":"members:added","label":"You were added to an account","allowed":true,"defaults":{"in_app":"immediate","email":"off","push":"immediate"}},{"name":"members:joined","label":"Someone joined the account","allowed":false,"defaults":{"in_app":"immediate","email":"digest","push":"off"}}]}"#;
    let (out, request) = run(&["notification-kinds"], 200, JSON, body);
    assert!(
        request.starts_with("GET /api/v1/notification-kinds HTTP/1.1\r\n"),
        "{request}"
    );
    assert_eq!(
        stdout(&out),
        "KIND            ALLOWED  IN APP     EMAIL   PUSH       LABEL
members:added   yes      immediate  off     immediate  You were added to an account
members:joined  no       immediate  digest  off        Someone joined the account
"
    );
}

#[test]
fn notification_preferences_distinguish_unavailable_push_from_off() {
    let body = r#"{"data":[
        {"kind":"members:added","allowed":true,"in_app":{"delivery":"immediate","source":"default"},"email":{"delivery":"off","source":"default"}},
        {"kind":"members:joined","allowed":true,"in_app":{"delivery":"immediate","source":"default"},"email":{"delivery":"digest","source":"default"},"push":{"delivery":"off","source":"default"}}
    ]}"#;
    let (out, _) = run(&["notification-preferences"], 200, JSON, body);
    let output = stdout(&out);
    assert!(output.contains("members:added   yes      immediate  off     -\n"));
    assert!(output.contains("members:joined  yes      immediate  digest  off\n"));
}

#[test]
fn notification_preferences_set_patches_and_marks_overrides() {
    let entries = r#"{"entries":[{"kind":"members:joined","channel":"email","delivery":"off"},{"kind":"members:joined","channel":"push","delivery":"immediate"}]}"#;
    let body = r#"{"data":[{"kind":"members:joined","allowed":true,"in_app":{"delivery":"immediate","source":"default"},"email":{"delivery":"off","source":"override"},"push":{"delivery":"immediate","source":"override"}}]}"#;
    let (out, request) = run(
        &["notification-preferences", "set", "--body", entries],
        200,
        JSON,
        body,
    );
    assert!(
        request.starts_with("PATCH /api/v1/me/notification-preferences HTTP/1.1\r\n"),
        "{request}"
    );
    assert!(request.ends_with(entries), "{request}");
    assert_eq!(
        stdout(&out),
        "KIND            ALLOWED  IN APP     EMAIL  PUSH
members:joined  yes      immediate  off*   immediate*

* your setting; the rest are defaults
"
    );
}

#[test]
fn notification_digest_prints_the_default_schedule() {
    let body = r#"{"data":{"cadence":"weekdays","weekday":1,"send_time":"07:00","time_zone":"Etc/UTC","enabled":true,"next_send_at":"2026-12-10T07:00:00.000000Z","active":false}}"#;
    let (out, request) = run(&["notification-digest"], 200, JSON, body);
    assert!(
        request.starts_with("GET /api/v1/me/notification-digest HTTP/1.1\r\n"),
        "{request}"
    );
    assert_eq!(
        stdout(&out),
        "Digest:     not active (the default, until you save one)
Schedule:   weekdays at 07:00 (Etc/UTC)
Next send:  2026-12-10T07:00:00.000000Z
"
    );
}

#[test]
fn notification_digest_set_patches_a_weekly_schedule() {
    let change =
        r#"{"cadence":"weekly","weekday":5,"send_time":"16:00","time_zone":"America/Chicago"}"#;
    let body = r#"{"data":{"cadence":"weekly","weekday":5,"send_time":"16:00","time_zone":"America/Chicago","enabled":false,"next_send_at":"2026-12-11T22:00:00.000000Z","active":true}}"#;
    let (out, request) = run(
        &["notification-digest", "set", "--body", change],
        200,
        JSON,
        body,
    );
    assert!(
        request.starts_with("PATCH /api/v1/me/notification-digest HTTP/1.1\r\n"),
        "{request}"
    );
    assert!(request.ends_with(change), "{request}");
    assert_eq!(
        stdout(&out),
        "Digest:     off
Schedule:   weekly on Friday at 16:00 (America/Chicago)
Next send:  2026-12-11T22:00:00.000000Z
"
    );
}

#[test]
fn preferences_get_and_set_print_personal_and_effective_time_zones() {
    let body = r#"{"data":{"time_zone":null,"effective_time_zone":"America/Chicago"}}"#;
    let (out, request) = run(&["preferences"], 200, JSON, body);
    assert!(
        request.starts_with("GET /api/v1/me/preferences HTTP/1.1\r\n"),
        "{request}"
    );
    assert_eq!(
        stdout(&out),
        "Time zone:  (account default)\nEffective:  America/Chicago\n"
    );

    let change = r#"{"time_zone":"Europe/London"}"#;
    let updated = r#"{"data":{"time_zone":"Europe/London","effective_time_zone":"Europe/London"}}"#;
    let (out, request) = run(
        &["preferences", "set", "--body", change],
        200,
        JSON,
        updated,
    );
    assert!(
        request.starts_with("PATCH /api/v1/me/preferences HTTP/1.1\r\n"),
        "{request}"
    );
    assert!(request.ends_with(change), "{request}");
    assert_eq!(
        stdout(&out),
        "Time zone:  Europe/London\nEffective:  Europe/London\n"
    );
}

#[test]
fn account_settings_get_and_set_print_account_time_zone() {
    let body = r#"{"data":{"time_zone":"Etc/UTC"}}"#;
    let (out, request) = run(&["account-settings"], 200, JSON, body);
    assert!(
        request.starts_with("GET /api/v1/account/settings HTTP/1.1\r\n"),
        "{request}"
    );
    assert_eq!(stdout(&out), "Time zone:  Etc/UTC\n");

    let change = r#"{"time_zone":"America/New_York"}"#;
    let updated = r#"{"data":{"time_zone":"America/New_York"}}"#;
    let (out, request) = run(
        &["account-settings", "set", "--body", change],
        200,
        JSON,
        updated,
    );
    assert!(
        request.starts_with("PATCH /api/v1/account/settings HTTP/1.1\r\n"),
        "{request}"
    );
    assert!(request.ends_with(change), "{request}");
    assert_eq!(stdout(&out), "Time zone:  America/New_York\n");
}

const FILE_JSON: &str = r#"{"data":{"id":"f1","uploader":"general","status":"ready","storage_provider":"r2","filename":"report.pdf","content_type":"application/pdf","byte_size":2450,"visibility":"private","etag":"abc123","checksum_sha256":"deadbeef","variants":{},"metadata":{},"uploaded_by_id":"u1","confirmed_at":"2026-12-10T10:00:00Z","inserted_at":"2026-12-10T10:00:00Z"}}"#;

#[test]
fn files_list_get_url_create_presign_confirm_and_delete() {
    let list_body = r#"{"data":[{"id":"f1","uploader":"general","status":"ready","storage_provider":"r2","filename":"report.pdf","content_type":"application/pdf","byte_size":2450,"visibility":"private","variants":{},"metadata":{},"inserted_at":"2026-12-10T10:00:00Z"}],"next_after":"f1"}"#;
    let (out, request) = run(
        &["files", "--query", "uploader=general&limit=1"],
        200,
        JSON,
        list_body,
    );
    assert!(out.status.success(), "{}", stderr(&out));
    assert!(
        request.starts_with("GET /api/v1/files?uploader=general&limit=1 HTTP/1.1\r\n"),
        "{request}"
    );
    assert_eq!(
        stdout(&out),
        "ID  SIZE    UPLOADER  TYPE             FILENAME\n\
         f1  2.5 KB  general   application/pdf  report.pdf\n\n\
         More: --query 'after=f1'\n"
    );

    let (out, _) = run(
        &["files", "list"],
        200,
        JSON,
        r#"{"data":[],"next_after":null}"#,
    );
    assert_eq!(stdout(&out), "No files.\n");

    let (out, request) = run(&["files", "get", "f1"], 200, JSON, FILE_JSON);
    assert!(out.status.success(), "{}", stderr(&out));
    assert!(
        request.starts_with("GET /api/v1/files/f1 HTTP/1.1\r\n"),
        "{request}"
    );
    assert!(stdout(&out).contains("Filename:    report.pdf\n"));
    assert!(stdout(&out).contains("Size:        2.5 KB\n"));
    assert!(stdout(&out).contains("ETag:        abc123\n"));
    assert!(stdout(&out).contains("SHA-256:     deadbeef\n"));

    let url_body = r#"{"data":{"url":"https://files.example/signed","expires_in":300,"disposition":"attachment"}}"#;
    let (out, request) = run(
        &["files", "url", "f1", "--query", "disposition=attachment"],
        200,
        JSON,
        url_body,
    );
    assert!(out.status.success(), "{}", stderr(&out));
    assert!(
        request.starts_with("GET /api/v1/files/f1/url?disposition=attachment HTTP/1.1\r\n"),
        "{request}"
    );
    assert_eq!(
        stdout(&out),
        "URL:          https://files.example/signed\n\
         Disposition:  attachment\n\
         Expires in:   300s\n"
    );

    let create_payload = r#"{"filename":"report.pdf","content_base64":"aGk="}"#;
    let (out, request) = run(
        &["files", "create", "--body", create_payload],
        201,
        JSON,
        FILE_JSON,
    );
    assert!(out.status.success(), "{}", stderr(&out));
    assert!(
        request.starts_with("POST /api/v1/files HTTP/1.1\r\n"),
        "{request}"
    );
    assert!(request.ends_with(create_payload), "{request}");

    let presign_req =
        r#"{"filename":"report.pdf","content_type":"application/pdf","byte_size":2450}"#;
    let presign_resp = r#"{"data":{"file":{"id":"f1","status":"pending"},"upload":{"method":"PUT","url":"https://r2.example/put","headers":{"content-type":"application/pdf"},"expires_in":300}}}"#;
    let (out, request) = run(
        &["files", "presign", "--body", presign_req],
        201,
        JSON,
        presign_resp,
    );
    assert!(out.status.success(), "{}", stderr(&out));
    assert!(
        request.starts_with("POST /api/v1/files/presign HTTP/1.1\r\n"),
        "{request}"
    );
    assert_eq!(
        stdout(&out),
        "File ID:     f1\n\
         Method:      PUT\n\
         URL:         https://r2.example/put\n\
         Expires in:  300s\n\
         Header:      content-type: application/pdf\n"
    );

    let (out, request) = run(&["files", "confirm", "f1"], 200, JSON, FILE_JSON);
    assert!(out.status.success(), "{}", stderr(&out));
    assert!(
        request.starts_with("POST /api/v1/files/f1/confirm HTTP/1.1\r\n"),
        "{request}"
    );

    let (out, request) = run(&["files", "delete", "f1"], 204, JSON, "");
    assert!(out.status.success(), "{}", stderr(&out));
    assert!(
        request.starts_with("DELETE /api/v1/files/f1 HTTP/1.1\r\n"),
        "{request}"
    );
    assert!(out.stdout.is_empty());
}

#[test]
fn account_inbound_webhook_commands_hit_account_paths_and_admin_stays_on_admin_paths() {
    let (out, request) = run(
        &["account-inbound-webhook-handlers"],
        200,
        JSON,
        r#"{"data":[]}"#,
    );
    assert!(out.status.success(), "{}", stderr(&out));
    assert!(
        request.starts_with("GET /api/v1/inbound-webhooks/handlers HTTP/1.1\r\n"),
        "{request}"
    );

    let (out, request) = run(&["inbound-webhook-handlers"], 200, JSON, r#"{"data":[]}"#);
    assert!(out.status.success(), "{}", stderr(&out));
    assert!(
        request.starts_with("GET /api/v1/admin/inbound-webhooks/handlers HTTP/1.1\r\n"),
        "{request}"
    );

    let body = r#"{"name":"Billing","handler":"example"}"#;
    let (out, request) = run(
        &[
            "account-inbound-webhook-endpoints",
            "create",
            "--body",
            body,
        ],
        201,
        JSON,
        r#"{"data":{"id":"ep1","secret":"whsec_test"}}"#,
    );
    assert!(out.status.success(), "{}", stderr(&out));
    assert!(
        request.starts_with("POST /api/v1/inbound-webhooks/endpoints HTTP/1.1\r\n"),
        "{request}"
    );
    assert!(request.ends_with(body), "{request}");

    let (out, request) = run(
        &["account-inbound-webhook-endpoints", "secret", "ep1"],
        200,
        JSON,
        r#"{"data":{"secret":"whsec_test"}}"#,
    );
    assert!(out.status.success(), "{}", stderr(&out));
    assert!(
        request.starts_with("GET /api/v1/inbound-webhooks/endpoints/ep1/secret HTTP/1.1\r\n"),
        "{request}"
    );

    let (out, request) = run(
        &["account-inbound-webhook-events", "replay", "ev1"],
        202,
        JSON,
        r#"{"id":"ev1","status":"pending"}"#,
    );
    assert!(out.status.success(), "{}", stderr(&out));
    assert!(
        request.starts_with("POST /api/v1/inbound-webhooks/events/ev1/replay HTTP/1.1\r\n"),
        "{request}"
    );
}

#[test]
fn account_flag_sends_x_goodbase_account_and_omits_it_by_default() {
    let body = r#"{"data":{"time_zone":"Etc/UTC"}}"#;

    let (out, request) = run(
        &["account-settings", "get", "--account", "acme-corp"],
        200,
        JSON,
        body,
    );
    assert!(out.status.success(), "{}", stderr(&out));
    assert!(
        request
            .to_lowercase()
            .contains("x-goodbase-account: acme-corp\r\n"),
        "{request}"
    );

    let (out, request) = run(&["account-settings", "get"], 200, JSON, body);
    assert!(out.status.success(), "{}", stderr(&out));
    assert!(
        !request.to_lowercase().contains("x-goodbase-account:"),
        "{request}"
    );

    let (out, request) = run(
        &["api", "GET", "/account/settings", "--account", "beta-co"],
        200,
        JSON,
        body,
    );
    assert!(out.status.success(), "{}", stderr(&out));
    assert!(
        request
            .to_lowercase()
            .contains("x-goodbase-account: beta-co\r\n"),
        "{request}"
    );
}

#[test]
fn account_flag_rejects_invalid_values_and_disallowed_commands() {
    let vars = [("URL", "http://127.0.0.1:1"), ("API_KEY", "sk_fixture")];

    let out = cli(
        &TempDir::new().unwrap(),
        &["account-settings", "--account", "bad\nvalue"],
        &vars,
        "",
    );
    assert_eq!(out.status.code(), Some(1));
    assert!(
        stderr(&out).contains("cannot be sent in an HTTP header"),
        "{}",
        stderr(&out)
    );

    let out = cli(
        &TempDir::new().unwrap(),
        &["account-settings", "--account", "   "],
        &vars,
        "",
    );
    assert_eq!(out.status.code(), Some(1));
    assert!(
        stderr(&out).contains("--account requires a non-empty slug"),
        "{}",
        stderr(&out)
    );

    for disallowed in [
        &["configure", "--account", "acme"][..],
        &["openapi", "--account", "acme"][..],
        &["push-devices", "register", "phone", "--account", "acme"][..],
        &["push-devices", "delete", "phone", "--account", "acme"][..],
        &["inbound-webhook-handlers", "--account", "acme"][..],
        &["inbound-webhook-endpoints", "list", "--account", "acme"][..],
        &["inbound-webhook-events", "list", "--account", "acme"][..],
        &["users", "list", "--account", "acme"][..],
        &["feature-flags", "enable", "f", "--account", "acme"][..],
        &["settings", "set", "a:b", "1", "--account", "acme"][..],
    ] {
        let out = cli(&TempDir::new().unwrap(), disallowed, &vars, "");
        assert_eq!(out.status.code(), Some(1), "{disallowed:?}");
        assert!(
            stderr(&out).contains("Unknown option: --account"),
            "{disallowed:?}: {}",
            stderr(&out)
        );
    }
}

#[test]
fn integration_reads_preserve_ids_filters_and_account() {
    let row = r#"{"id":"9007199254740993","provider":"demo","status":"active","expires_at":null,"health":{"outcome":"unknown","observed_at":null,"next_retry_at":null}}"#;
    let providers = r#"{"data":[{"slug":"demo","name":"Demo","connected":true,"browser_path":"/integrations/acme/demo"}]}"#;
    let page = format!(r#"{{"data":[{row}],"next_after_id":"9007199254740993"}}"#);
    let detail = format!(r#"{{"data":{row}}}"#);
    for (args, path, body, expected) in [
        (vec!["providers"], "providers", providers, "connected=true"),
        (
            vec![
                "connections",
                "--query",
                "provider=demo&after_id=42&limit=1",
            ],
            "connections?provider=demo&after_id=42&limit=1",
            &page,
            "after_id=9007199254740993",
        ),
        (
            vec!["show", "9007199254740993"],
            "connections/9007199254740993",
            &detail,
            "health=unknown",
        ),
    ] {
        let mut command = vec!["integrations", "--account", "acme"];
        command.extend(args);
        let (out, request) = run(&command, 200, JSON, body);
        assert!(out.status.success(), "{}", stderr(&out));
        assert!(request.starts_with(&format!("GET /api/v1/integrations/{path} HTTP")));
        assert!(
            request
                .to_lowercase()
                .contains("x-goodbase-account: acme\r\n")
        );
        assert!(
            request
                .to_lowercase()
                .contains("authorization: bearer sk_fixture\r\n")
        );
        assert!(stdout(&out).contains(expected));
        assert!(!stdout(&out).contains("/integrations/"));
        command.push("--json");
        let (out, _) = run(&command, 200, JSON, body);
        assert_eq!(stdout(&out), format!("{body}\n"));
        let (out, _) = run(
            &command,
            503,
            JSON,
            r#"{"errors":{"detail":"Unavailable"}}"#,
        );
        assert_eq!(out.status.code(), Some(1));
        assert!(stderr(&out).contains("503"));
        assert!(!stderr(&out).contains("sk_fixture"));
    }
}

#[test]
fn search_resources_prints_server_limits_even_for_an_empty_catalog() {
    let limits = r#"{"suggest_default":3,"suggest_max":9,"search_default":11,"search_max":42,"resolve_max":17,"term_max":250}"#;
    for (data, expected) in [
        ("[]", "No searchable resources."),
        (
            r#"[{"name":"customers","label":"Customers","operations":["search"],"filters":{},"metadata":{}}]"#,
            "customers  Customers  search",
        ),
    ] {
        let body = format!(r#"{{"data":{data},"limits":{limits}}}"#);
        let (out, _) = run(&["search", "resources"], 200, JSON, &body);
        let output = stdout(&out);
        assert!(output.contains(expected), "{output}");
        for limit in [
            "suggest_default: 3",
            "suggest_max: 9",
            "search_default: 11",
            "search_max: 42",
            "resolve_max: 17",
            "term_max: 250",
        ] {
            assert!(output.lines().any(|line| line.trim() == limit), "{output}");
        }
    }
}

#[test]
fn browser_links_are_opt_in_and_stay_on_the_server() {
    for path in [
        "/integrations/acme/demo",
        "//bad.example",
        "/integrations/../demo",
        "/integrations/foreign/demo",
        "/integrations/acme/other",
        "/integrations/acme/demo?code=canary",
    ] {
        let body = format!(
            r#"{{"data":[{{"slug":"demo","name":"Demo","connected":false,"browser_path":"{path}"}}]}}"#
        );
        let (out, _) = run(
            &[
                "integrations",
                "providers",
                "--browser-link",
                "--account",
                "acme",
            ],
            200,
            JSON,
            &body,
        );
        assert!(out.status.success(), "{}", stderr(&out));
        assert_eq!(
            stdout(&out).contains("http://127.0.0.1:"),
            path == "/integrations/acme/demo",
            "{}",
            stdout(&out)
        );
        assert!(!stdout(&out).contains("canary"));
    }
}

#[test]
fn integration_json_fails_closed_on_unexpected_fields() {
    let body = r#"{"data":[{"slug":"demo","name":"Demo","connected":false,"browser_path":null,"access_token":"secret-canary"}]}"#;
    let (out, _) = run(&["integrations", "providers", "--json"], 200, JSON, body);
    assert_eq!(out.status.code(), Some(1));
    assert!(out.stdout.is_empty());
    assert!(!stderr(&out).contains("canary"));
}

#[test]
fn integration_errors_do_not_echo_server_data() {
    let (out, _) = run(
        &["integrations", "connections"],
        503,
        JSON,
        r#"{"errors":{"detail":"secret-canary"}}"#,
    );
    assert_eq!(out.status.code(), Some(1));
    assert!(stderr(&out).contains("503"));
    assert!(!stderr(&out).contains("canary"));
}

#[test]
fn search_query_posts_the_body_and_prints_hits_and_continuations() {
    let body = r#"{"q":"acme","resources":["customers","projects"]}"#;
    let response = r#"{"data":[{"resource":"customers","id":"1","title":"Acme","subtitle":null}],"groups":[{"resource":"customers","label":"Customers","status":"ok","next_after":"c1"},{"resource":"projects","label":"Projects","status":"failed","reason":"timeout","retry_after":"p0"}],"partial":true,"warnings":[]}"#;
    let (out, request) = run(&["search", "--body", body], 200, JSON, response);
    assert!(
        request.starts_with("POST /api/v1/search HTTP/1.1\r\n"),
        "{request}"
    );
    assert!(request.ends_with(body), "{request}");
    assert_eq!(
        stdout(&out),
        "RESOURCE   ID  TITLE  SUBTITLE
customers  1   Acme   -

More customers: add \"group\": \"customers\", \"after\": \"c1\"

projects failed (timeout). Retry: add \"group\": \"projects\", \"after\": \"p0\"
"
    );
}

#[test]
fn crm_writes_combine_repeatable_emails_and_a_note_with_json_fields() {
    let (out, request) = run(
        &[
            "crm-contacts",
            "upsert",
            "--email",
            "first@example.com",
            "--email=second@example.com",
            "--note",
            "Met at \"Demo\"",
            "--body",
            r#"{"given_name":"Jane"}"#,
        ],
        200,
        JSON,
        r#"{"data":{}}"#,
    );
    assert!(out.status.success(), "{}", stderr(&out));
    assert!(request.starts_with("POST /api/v1/crm/contacts/upsert HTTP/1.1"));
    let body: serde_json::Value =
        serde_json::from_str(request.split_once("\r\n\r\n").unwrap().1).unwrap();
    assert_eq!(
        body,
        serde_json::json!({
            "given_name": "Jane",
            "emails": [{"address":"first@example.com","pref":1},{"address":"second@example.com"}],
            "notes": [{"content":"Met at \"Demo\""}]
        })
    );
}

#[test]
fn crm_body_only_is_unchanged_and_conflicting_email_inputs_fail_locally() {
    let body = r#"{ "emails": [{"address":"one@example.org","type":"work"}] }"#;
    let (out, request) = run(&["crm-contacts", "create", "--body", body], 201, JSON, "{}");
    assert!(out.status.success(), "{}", stderr(&out));
    assert!(request.ends_with(body));
    let (out, request) = run(
        &[
            "crm-contacts",
            "update",
            "c1",
            "--body",
            body,
            "--email",
            "two@example.org",
        ],
        200,
        JSON,
        "{}",
    );
    assert!(request.is_empty());
    assert!(!out.status.success());
    assert!(stderr(&out).contains("--body"), "{}", stderr(&out));
}

#[test]
fn crm_notes_route_both_ids_and_send_content() {
    let (out, request) = run(
        &[
            "crm-contacts",
            "note",
            "add",
            "c1",
            "--note",
            "Call tomorrow",
        ],
        201,
        JSON,
        r#"{"data":{"id":"n1"}}"#,
    );
    assert!(out.status.success(), "{}", stderr(&out));
    assert!(request.starts_with("POST /api/v1/crm/contacts/c1/notes HTTP/1.1"));
    assert!(request.ends_with(r#"{"content":"Call tomorrow"}"#));
    let (out, request) = run(
        &["crm-contacts", "note", "delete", "c1", "n/1"],
        204,
        JSON,
        "",
    );
    assert!(out.status.success(), "{}", stderr(&out));
    assert!(request.starts_with("DELETE /api/v1/crm/contacts/c1/notes/n%2F1 HTTP/1.1"));
    assert!(out.stdout.is_empty());
}

#[test]
fn crm_vcard_preserves_crlf_and_account_selection() {
    let card = "BEGIN:VCARD\r\nVERSION:4.0\r\nFN:Zoë\r\nEND:VCARD\r\n";
    let (out, request) = run(
        &["crm-contacts", "vcard", "c1", "--account", "acme"],
        200,
        "text/vcard",
        card,
    );
    assert!(out.status.success(), "{}", stderr(&out));
    assert!(request.starts_with("GET /api/v1/crm/contacts/c1/vcard HTTP/1.1"));
    assert!(
        request
            .to_lowercase()
            .contains("accept: text/vcard, application/json\r\n")
    );
    assert!(request.contains("acme"));
    assert_eq!(out.stdout, card.as_bytes());
}

#[test]
fn account_profiles_separate_operator_requests_from_tenant_reads() {
    let (out, request) = run(
        &["account-profile", "usage", "--account", "beta"],
        200,
        JSON,
        "{}",
    );
    assert!(out.status.success(), "{}", stderr(&out));
    assert!(request.starts_with("GET /api/v1/account/usage "));
    assert!(request.to_lowercase().contains("x-goodbase-account: beta"));
    let (out, request) = run(
        &["admin-profiles", "query", "--body", r#"{"action":"list"}"#],
        200,
        JSON,
        "{}",
    );
    assert!(out.status.success(), "{}", stderr(&out));
    assert!(request.starts_with("POST /api/v1/admin/account-profiles/query "));
    assert!(!request.to_lowercase().contains("x-goodbase-account:"));
}

#[test]
fn keys_name_an_account_only_when_the_caller_does() {
    let service = "sk_sa_0123456789012345678901234567890123456789abc";
    let admin = "sk_adm_0123456789012345678901234567890123456789abc";
    let custom = "acme_adm_0123456789012345678901234567890123456789abc";
    let token = "AbCd12345678AbCd12345678AbCd12345678AbCd12345678";
    for (key, args, expected) in [
        (service, &["files"][..], None),
        (admin, &["account-settings"], None),
        (custom, &["account-settings"], None),
        (
            admin,
            &["account-settings", "--account", "beta"],
            Some("beta"),
        ),
        (
            custom,
            &["account-settings", "--account", "beta"],
            Some("beta"),
        ),
        (token, &["files"], Some("alpha")),
    ] {
        let (address, server) = serve(200, JSON, r#"{"data":[]}"#);
        let url = format!("http://{address}");
        let vars = [
            ("URL", url.as_str()),
            ("API_KEY", key),
            ("ACCOUNT", "alpha"),
        ];
        let out = cli(&TempDir::new().unwrap(), args, &vars, "");
        assert!(out.status.success(), "{}", stderr(&out));
        let request = server.join().to_lowercase();
        let sent = request
            .lines()
            .find_map(|line| line.strip_prefix("x-goodbase-account: "));
        assert_eq!(sent, expected, "{key} {args:?}");
    }
    // Ignoring the option could change the wrong account.
    let (address, server) = serve(200, JSON, "{}");
    let url = format!("http://{address}");
    let vars = [("URL", url.as_str()), ("API_KEY", service)];
    let out = cli(
        &TempDir::new().unwrap(),
        &["files", "--account", "beta"],
        &vars,
        "",
    );
    assert_eq!(out.status.code(), Some(1));
    assert!(stderr(&out).contains("Omit --account"));
    assert_eq!(server.join(), "");
}

#[test]
fn a_new_service_account_key_is_shown_once_with_a_warning() {
    let body = r#"{"data":{"credential":{"id":"c1","name":"CI","scopes":["api:read"],"expires_at":"2027-01-18T22:30:00Z"},"token":"sk_sa_new"}}"#;
    let change = r#"{"name":"CI","scopes":["api:read"],"expires_at":"2027-01-18T22:30:00Z"}"#;
    let args = [
        "service-accounts",
        "credential",
        "create",
        "s1",
        "--body",
        change,
    ];
    let (out, request) = run(&args, 201, JSON, body);
    assert!(request.starts_with("POST /api/v1/service-accounts/s1/credentials "));
    assert!(request.ends_with(change));
    assert_eq!(stdout(&out).matches("sk_sa_new").count(), 1);
    assert!(stdout(&out).contains("not shown again"));
    let (out, request) = run(
        &["service-accounts", "credential", "revoke", "s1", "c1"],
        200,
        JSON,
        "{}",
    );
    assert!(out.status.success());
    assert!(request.starts_with("DELETE /api/v1/service-accounts/s1/credentials/c1 "));
}

#[test]
fn a_new_oauth_client_is_shown_with_its_id_and_secret_once() {
    let body = r#"{"data":{"credential":{"id":"c1","kind":"oauth_client","name":"CI","scopes":["api:read"],"expires_at":null},"client_id":"client-1","client_secret":"gbsa_sec_new"}}"#;
    let change = r#"{"kind":"oauth_client","name":"CI","scopes":["api:read"]}"#;
    let args = [
        "service-accounts",
        "credential",
        "create",
        "s1",
        "--body",
        change,
    ];
    let (out, request) = run(&args, 201, JSON, body);
    assert!(request.ends_with(change));
    let text = stdout(&out);
    assert_eq!(text.matches("gbsa_sec_new").count(), 1);
    assert!(text.contains("client-1") && text.contains("never"));
    assert!(text.contains("not shown again"), "{text}");
}

#[test]
fn the_credential_list_tells_keys_from_oauth_clients() {
    let list = r#"{"data":[{"id":"c1","name":"CI","kind":"oauth_client","status":"active","secret_prefix":"gbsa_sec_ab","scopes":["api:read"],"expires_at":null,"last_used_at":null}]}"#;
    let (out, _) = run(
        &["service-accounts", "credential", "list", "s1"],
        200,
        JSON,
        list,
    );
    assert!(stdout(&out).contains("CI    oauth_client  active"));
}

#[test]
fn service_accounts_show_what_a_change_needs() {
    let list = r#"{"data":[{"id":"s1","name":"Export","purpose":"Nightly","status":"active"}],"next_after":"s1"}"#;
    let (out, _) = run(&["service-accounts"], 200, JSON, list);
    assert_eq!(
        stdout(&out),
        "ID  NAME    STATUS  PURPOSE\ns1  Export  active  Nightly\n\nMore: --query 'after=s1'\n"
    );
    let one = r#"{"data":{"id":"s1","name":"Export","purpose":"Nightly","status":"active","reason":"Created","daily_usd_cents":null,"assigned_permissions":["files:view"],"effective_permissions":[],"external_effective_permissions":["files:view"],"lock_version":3}}"#;
    let (out, _) = run(&["service-accounts", "get", "s1"], 200, JSON, one);
    assert!(
        stdout(&out).contains("Lock version:       3\n"),
        "{}",
        stdout(&out)
    );
}

#[test]
fn users_are_searched_paged_and_shown() {
    let page = r#"{"data":[{"id":"u1","email":"a@example.com","superadmin":false,"confirmed":true,"account_count":2}],"next_after":"WyJh"}"#;
    let (out, request) = run(
        &[
            "users", "--search", "a+b&c@", "--limit", "1", "--after", "Wy_-",
        ],
        200,
        JSON,
        page,
    );
    assert!(
        request.starts_with("GET /api/v1/admin/users?search=a%2Bb%26c%40&limit=1&after=Wy_- "),
        "{request}"
    );
    assert_eq!(
        stdout(&out),
        "\
EMAIL          ACCOUNTS  SUPERADMIN  CONFIRMED  ID
a@example.com  2         no          yes        u1

More: --after WyJh
"
    );

    let user = r#"{"data":{"id":"u1","email":"a@example.com","superadmin":true,"confirmed_at":null,"inserted_at":"2026-12-29T00:00:00Z","memberships":[{"account_slug":"acme","account_name":"Acme","account_status":"active","roles":[{"name":"Owner"},{"name":"Billing"}]}]}}"#;
    let (out, request) = run(&["users", "get", "a@example.com"], 200, JSON, user);
    assert!(
        request.starts_with("GET /api/v1/admin/users/a%40example%2Ecom "),
        "{request}"
    );
    assert_eq!(
        stdout(&out),
        "\
ID:         u1
Email:      a@example.com
Superadmin: yes
Confirmed:  -
Created:    2026-12-29T00:00:00Z

ACCOUNT  NAME  STATUS  ROLES
acme     Acme  active  Owner, Billing
"
    );
}

#[test]
fn settings_are_listed_shown_and_changed() {
    let days = r#"{"key":"log:days","label":"Days","description":"Kept","type":"integer","value":14,"base_value":7,"default":7,"origin":"override","locked":false,"env":"LOG_DAYS","min":1,"max":null,"max_length":null,"options":null}"#;
    let pin = r#"{"key":"app:pin","value":"[REDACTED]","origin":"env","locked":true,"env":"PIN"}"#;
    let list = format!(
        r#"{{"data":[{{"key":"log","settings":[{days}]}},{{"key":"app","settings":[{pin}]}}]}}"#
    );
    let (out, request) = run(&["settings", "--source", "a b"], 200, JSON, &list);
    assert!(
        request.starts_with("GET /api/v1/admin/settings?source=a%20b "),
        "{request}"
    );
    assert_eq!(
        stdout(&out),
        "\
KEY       VALUE       FROM
log:days  14          override
app:pin   [REDACTED]  locked by PIN
"
    );

    let one = format!(r#"{{"data":{days}}}"#);
    let (out, request) = run(&["settings", "get", "log:days"], 200, JSON, &one);
    assert!(request.starts_with("GET /api/v1/admin/settings/log%3Adays "));
    assert!(stdout(&out).contains("Value:            14\n"));
    assert!(stdout(&out).contains("Minimum:          1\n"));
    assert!(!stdout(&out).contains("Maximum"));

    let changed = format!(r#"{{"data":[{days}]}}"#);
    for (args, sent) in [
        (
            &["settings", "set", "log:days", "14"][..],
            r#"{"setting_values":{"log:days":"14"}}"#,
        ),
        (
            &["settings", "set", "log:days", "--", "-5"],
            r#"{"setting_values":{"log:days":"-5"}}"#,
        ),
        (
            &["settings", "reset", "log:days"],
            r#"{"reset":["log:days"]}"#,
        ),
        (
            &["settings", "apply", "--body", r#"{"reset":["a:b"]}"#],
            r#"{"reset":["a:b"]}"#,
        ),
    ] {
        let (out, request) = run(args, 200, JSON, &changed);
        assert!(out.status.success(), "{}", stderr(&out));
        assert!(
            request.starts_with("PATCH /api/v1/admin/settings "),
            "{request}"
        );
        assert!(request.ends_with(sent), "{request}");
        assert!(stdout(&out).contains("log:days  14     override"));
    }
}

#[test]
fn a_setting_is_read_from_standard_input_without_its_last_newline() {
    for (input, sent) in [
        ("s3cret\n", r#"{"setting_values":{"app:pin":"s3cret"}}"#),
        ("a\n\r\n", r#"{"setting_values":{"app:pin":"a\n"}}"#),
        ("s3cret", r#"{"setting_values":{"app:pin":"s3cret"}}"#),
    ] {
        let (address, server) = serve(200, JSON, r#"{"data":[]}"#);
        let url = format!("http://{address}");
        let vars = [("URL", url.as_str()), ("API_KEY", "sk_fixture")];
        let args = ["settings", "set", "app:pin", "-"];
        let out = cli(&TempDir::new().unwrap(), &args, &vars, input);
        assert!(out.status.success(), "{}", stderr(&out));
        let request = server.join();
        assert!(request.ends_with(sent), "{request}");
    }
}

#[test]
fn missing_arguments_are_named_before_a_request_is_sent() {
    let vars = [("URL", "http://127.0.0.1:9"), ("API_KEY", "sk_fixture")];
    for (args, message) in [
        (&["settings", "set"][..], "key required."),
        (&["settings", "set", "a:b"], "value required."),
        (&["settings", "reset"], "key required."),
        (
            &["settings", "set", "a:b", "1", "2"],
            "Unexpected argument: 2.",
        ),
    ] {
        let out = cli(&TempDir::new().unwrap(), args, &vars, "");
        assert_eq!(out.status.code(), Some(1), "{args:?}");
        assert!(stderr(&out).contains(message), "{}", stderr(&out));
    }
}

const FLAG: &str = r#"{"data":{"name":"checkout","description":"New","enabled":false,"rollout":{"type":"accounts","basis_points":1250,"percentage":12.5},"accounts":[{"slug":"acme","enabled":false}],"users":[{"email":"a@example.com","enabled":true}],"groups":[]}}"#;

#[test]
fn feature_flag_changes_send_one_request_each() {
    for (args, line, body) in [
        (
            &["create", "checkout", "--description", "New"][..],
            "POST /api/v1/admin/feature-flags ",
            r#"{"description":"New","enabled":false,"name":"checkout"}"#,
        ),
        (
            &["create", "checkout", "--enabled"],
            "POST /api/v1/admin/feature-flags ",
            r#"{"enabled":true,"name":"checkout"}"#,
        ),
        (
            &["update", "checkout", "--description", ""],
            "PATCH /api/v1/admin/feature-flags/checkout ",
            r#"{"description":""}"#,
        ),
        (
            &["enable", "checkout"],
            "PUT /api/v1/admin/feature-flags/checkout/enabled ",
            r#"{"enabled":true}"#,
        ),
        (
            &["disable", "checkout"],
            "PUT /api/v1/admin/feature-flags/checkout/enabled ",
            r#"{"enabled":false}"#,
        ),
        (
            &["rollout", "checkout", "accounts", "12.5%"],
            "PUT /api/v1/admin/feature-flags/checkout/rollout ",
            r#"{"percentage":12.5,"type":"accounts"}"#,
        ),
        (
            &["rollout", "checkout", "none"],
            "PUT /api/v1/admin/feature-flags/checkout/rollout ",
            r#"{"type":"none"}"#,
        ),
        (
            &["override", "checkout", "on", "--for-user", "a@example.com"],
            "PUT /api/v1/admin/feature-flags/checkout/users/a%40example%2Ecom ",
            r#"{"enabled":true}"#,
        ),
        (
            &["override", "checkout", "off", "--for-account", "acme"],
            "PUT /api/v1/admin/feature-flags/checkout/accounts/acme ",
            r#"{"enabled":false}"#,
        ),
        (
            &["override", "checkout", "clear", "--for-group", "beta"],
            "DELETE /api/v1/admin/feature-flags/checkout/groups/beta ",
            "",
        ),
    ] {
        let args = [&["feature-flags"], args].concat();
        let (out, request) = run(&args, 200, JSON, FLAG);
        assert!(out.status.success(), "{args:?}: {}", stderr(&out));
        assert!(request.starts_with(line), "{request}");
        assert_eq!(request.split_once("\r\n\r\n").unwrap().1, body, "{args:?}");
        assert_eq!(
            stdout(&out),
            "\
Flag:         checkout
Description:  New
For everyone: off
Rollout:      12.5% of accounts

OVERRIDE  FOR            STATE
user      a@example.com  on
account   acme           off
"
        );
    }
}

#[test]
fn feature_flags_are_listed_and_evaluated() {
    let list = r#"{"data":[{"name":"checkout","description":null,"enabled":true,"rollout":{"type":"users","percentage":25.0},"account_count":2,"user_count":1,"group_count":0,"status":"configured"}]}"#;
    let (out, request) = run(&["feature-flags"], 200, JSON, list);
    assert!(request.starts_with("GET /api/v1/admin/feature-flags "));
    assert_eq!(
        stdout(&out),
        "\
FLAG      STATE  ROLLOUT       OVERRIDES  STATUS      DESCRIPTION
checkout  on     25% of users  3          configured  -
"
    );
    let answer = r#"{"data":{"flag_name":"checkout","enabled":true,"reason":"rollout:users:5000","score":12,"account_slug":null,"user_email":"a@example.com"}}"#;
    let (out, request) = run(
        &[
            "feature-flags",
            "evaluate",
            "checkout",
            "--for-user",
            "a+b@example.com",
            "--for-account",
            "acme",
        ],
        200,
        JSON,
        answer,
    );
    assert!(
        request.starts_with(
            "GET /api/v1/admin/feature-flags/checkout/evaluation?account=acme&user=a%2Bb%40example%2Ecom "
        ),
        "{request}"
    );
    assert!(
        stdout(&out).contains("State:         on\n"),
        "{}",
        stdout(&out)
    );
    assert!(stdout(&out).contains("Rollout score: 12\n"));
}

#[test]
fn a_flag_is_deleted_only_when_its_name_is_repeated() {
    let args = [
        "feature-flags",
        "delete",
        "checkout",
        "--confirm",
        "checkout",
    ];
    let (out, request) = run(&args, 204, JSON, "");
    assert!(request.starts_with("DELETE /api/v1/admin/feature-flags/checkout "));
    assert_eq!(stdout(&out), "Deleted checkout.\n");

    let vars = [("URL", "http://127.0.0.1:9"), ("API_KEY", "sk_fixture")];
    for (args, message) in [
        (&["delete", "checkout"][..], "--confirm is required."),
        (
            &["delete", "checkout", "--confirm", "chekout"],
            "--confirm checkout",
        ),
        (&["override", "checkout", "on"], "Name one target"),
        (
            &[
                "override",
                "checkout",
                "on",
                "--for-user",
                "a@b",
                "--for-group",
                "g",
            ],
            "Name one target",
        ),
        (
            &["override", "checkout", "maybe", "--for-group", "g"],
            "Unknown state: maybe",
        ),
        (&["rollout", "checkout", "users"], "percent required."),
        (
            &["rollout", "checkout", "none", "5"],
            "none takes no percentage",
        ),
        (
            &["rollout", "checkout", "users", "lots"],
            "Not a percentage: lots",
        ),
        (&["create"], "name required."),
    ] {
        let args = [&["feature-flags"], args].concat();
        let out = cli(&TempDir::new().unwrap(), &args, &vars, "");
        assert_eq!(out.status.code(), Some(1), "{args:?}");
        assert!(stderr(&out).contains(message), "{args:?}: {}", stderr(&out));
    }
}
