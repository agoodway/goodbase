mod common;
use common::{cli, fill, serve, serve_with};
use std::process::Output;
use tempfile::TempDir;

const JSON: &str = "application/json";
const ME: &str = r#"{"data":{"user":{"id":"u1","email":"user@example.com"},"account":{"id":"a1","name":"Acme Corp","slug":"acme-corp"},"api_key":{"id":"k1","name":"verify","scopes":["api:read","api:write"],"expires_at":null},"owner":true,"permissions":["api_keys:use","members:view"]}}"#;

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
User:        user@example.com
Account:     Acme Corp (acme-corp)
API key:     verify (api:read, api:write)
Expires:     never
Owner:       yes
Permissions: api_keys:use, members:view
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
fn me_shows_an_expiry_and_copes_with_missing_fields() {
    let body = r#"{"data":{"user":{"email":"a@b.c"},"api_key":{"name":"ci","scopes":["api:read"],"expires_at":"2027-01-01T00:00:00Z"},"owner":false,"permissions":[]}}"#;
    let (out, _) = run(&["me", "get"], 200, JSON, body);
    assert_eq!(
        stdout(&out),
        "\
User:        a@b.c
Account:     - (-)
API key:     ci (api:read)
Expires:     2027-01-01T00:00:00Z
Owner:       no
Permissions: -
"
    );
}

#[test]
fn an_error_detail_is_printed_with_its_status() {
    let body = r#"{"errors":{"detail":"Unauthorized - valid API key required"}}"#;
    let (out, _) = run(&["me"], 401, JSON, body);
    assert_eq!(out.status.code(), Some(1));
    assert_eq!(
        stderr(&out),
        "Error: 401 Unauthorized - valid API key required\n"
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
            "Error: no API key configured. Run '{bin} configure --api-key <key>' or set {PREFIX}_API_KEY.\n"
        )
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
    let out = std::process::Command::new(common::BIN)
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
fn notification_kinds_prints_who_may_receive_each() {
    let body = r#"{"data":[{"name":"members:added","label":"You were added to an account","allowed":true,"defaults":{"in_app":"immediate","email":"off"}},{"name":"members:joined","label":"Someone joined the account","allowed":false,"defaults":{"in_app":"immediate","email":"digest"}}]}"#;
    let (out, request) = run(&["notification-kinds"], 200, JSON, body);
    assert!(
        request.starts_with("GET /api/v1/notification-kinds HTTP/1.1\r\n"),
        "{request}"
    );
    assert_eq!(
        stdout(&out),
        "KIND            ALLOWED  IN APP     EMAIL   LABEL
members:added   yes      immediate  off     You were added to an account
members:joined  no       immediate  digest  Someone joined the account
"
    );
}

#[test]
fn notification_preferences_set_patches_and_marks_overrides() {
    let entries = r#"{"entries":[{"kind":"members:joined","channel":"email","delivery":"off"}]}"#;
    let body = r#"{"data":[{"kind":"members:joined","allowed":true,"in_app":{"delivery":"immediate","source":"default"},"email":{"delivery":"off","source":"override"}}]}"#;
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
        "KIND            ALLOWED  IN APP     EMAIL
members:joined  yes      immediate  off*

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
