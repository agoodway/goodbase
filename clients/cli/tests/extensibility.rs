mod common;
use common::{cli, serve};
use goodbase_cli::{
    APP,
    args::{Args, FlagKind, FlagSpec},
    client::{AuthScheme, Client, MultipartPart, RequestBody, Response, ResponseMode},
    commands::{Method, Resource, op},
    dispatch, format,
};
use std::{fs, io::Read};
use tempfile::TempDir;

#[test]
fn config_path_account_and_transport_precedence() {
    let home = TempDir::new().unwrap();
    let xdg = home.path().join(".config").join(APP.bin_name);
    fs::create_dir_all(&xdg).unwrap();
    let legacy = home.path().join(common::config_file());
    let env = home.path().join("env.json");
    let flag = home.path().join("flag.json");
    for (path, expected) in [
        (xdg.join("config.json"), "xdg"),
        (legacy, "legacy"),
        (env.clone(), "env"),
        (flag.clone(), "flag"),
        (flag.clone(), "account"),
        (flag.clone(), "explicit"),
    ] {
        let (address, server) = serve(200, "application/json", "{}");
        let config = serde_json::json!({"default_env":"dev","default_account":if matches!(expected,"account"|"explicit") {"stored"} else {expected},"environments":[{"name":"dev","api_key":"secret","base_url":format!("http://{address}")}]});
        fs::write(path, config.to_string()).unwrap();
        let mut vars = vec![("TIMEOUT", "invalid")];
        if env.exists() {
            vars.push(("CONFIG", env.to_str().unwrap()));
        }
        let mut args = vec![
            "me",
            "--header",
            "X-Test: one",
            "--header=X-Other: two",
            "--timeout=2",
        ];
        if flag.exists() {
            args.extend(["--config", flag.to_str().unwrap()]);
        }
        if matches!(expected, "account" | "explicit") {
            vars.push(("ACCOUNT", "account"));
        }
        if expected == "explicit" {
            args.push("--account=explicit");
        }
        let out = common::stock_cli(&home, &args, &vars, "");
        let request = server.join().to_lowercase();
        assert!(out.status.success(), "{:?}", out.stderr);
        assert!(request.contains(&format!("x-goodbase-account: {expected}")));
        assert!(request.contains("x-test: one") && request.contains("x-other: two"));
    }
}

#[test]
fn typed_flags_drive_a_local_command() {
    const RESOURCE: Resource =
        Resource {
            name: "local",
            summary: "local",
            help: "",
            default: "run",
            operations: &[
                op("other", Method::Get, "/other").flags(&[FlagSpec {
                    name: "--tag",
                    kind: FlagKind::Switch,
                    required: false,
                    repeatable: false,
                    help: "toggle tags",
                }]),
                op("run", Method::Get, "/local")
                    .api_prefix("/v2")
                    .public()
                    .flags(&[
                        FlagSpec {
                            name: "--verbose",
                            kind: FlagKind::Switch,
                            required: false,
                            repeatable: false,
                            help: "verbose",
                        },
                        FlagSpec {
                            name: "--tag",
                            kind: FlagKind::Value,
                            required: true,
                            repeatable: true,
                            help: "labels",
                        },
                    ])
                    .handler(|ctx, args| {
                        assert_eq!(ctx.operation.name, "run");
                        assert_eq!(ctx.request.path, "/v2/local");
                        assert!(args.switch("--verbose"));
                        Ok(format::kv(&[(
                            "Tags",
                            &args.values("--tag").collect::<Vec<_>>().join(","),
                        )])
                        .into_bytes())
                    }),
            ],
        };
    let run = |argv: &[&str]| {
        dispatch(
            &RESOURCE,
            &argv.iter().map(|v| v.to_string()).collect::<Vec<_>>(),
        )
    };
    assert_eq!(
        run(&["--verbose", "run", "--tag=a", "--tag", "b"]).unwrap(),
        b"Tags: a,b\n"
    );
    assert_eq!(
        run(&["--tag", "b", "run", "--verbose"]).unwrap(),
        b"Tags: b\n"
    );
    assert_eq!(
        run(&["--tag", "other", "run", "--verbose"]).unwrap(),
        b"Tags: other\n"
    );
    for argv in [
        &["--tag=a", "--verbose", "--verbose"][..],
        &["--verbose"],
        &["--tag"],
        &["--tag=a", "--verbose=1"],
    ] {
        assert!(run(argv).is_err());
    }
}

#[test]
fn raw_multipart_stream_and_header_redaction() {
    let argv = ["--header=X-Test: sensitive".to_string()];
    let client = Client::new(&Args::parse(&argv)).unwrap();
    let (address, server) = serve(200, "application/octet-stream", "bytes");
    let auth = AuthScheme::ApiKey {
        header: "X-Api-Key".into(),
        value: "private".into(),
    };
    let Response::Bytes(bytes) = client
        .send(
            Method::Put,
            &format!("http://{address}/raw"),
            &auth,
            Some(RequestBody::Raw {
                content_type: "image/png".into(),
                bytes: b"a\0b".to_vec(),
            }),
            ResponseMode::Bytes,
        )
        .unwrap()
    else {
        panic!()
    };
    assert_eq!(bytes, b"bytes");
    let request = server.join().to_lowercase();
    assert!(
        request.ends_with("a\0b")
            && request.contains("content-type: image/png")
            && request.contains("x-api-key: private")
    );
    let (address, server) = serve(200, "text/event-stream", "data: ok\n\n");
    let part = MultipartPart {
        name: "file".into(),
        filename: Some("hello.bin".into()),
        content_type: Some("application/octet-stream".into()),
        bytes: b"a\0b".to_vec(),
    };
    let Response::Stream(mut stream) = client
        .send(
            Method::Post,
            &format!("http://{address}/upload"),
            &AuthScheme::None,
            Some(RequestBody::Multipart(vec![part])),
            ResponseMode::Stream,
        )
        .unwrap()
    else {
        panic!()
    };
    let mut output = String::new();
    stream.read_to_string(&mut output).unwrap();
    assert_eq!(output, "data: ok\n\n");
    let request = server.join().to_lowercase();
    assert!(
        request.contains("multipart/form-data; boundary=")
            && request.contains("filename=\"hello.bin\"")
            && request.contains("a\0b\r\n--")
    );
    let (address, server) = serve(
        403,
        "application/json",
        r#"{"errors":{"detail":"private sensitive"}}"#,
    );
    let error = client
        .send(
            Method::Get,
            &format!("http://{address}/"),
            &auth,
            None,
            ResponseMode::Json,
        )
        .err()
        .unwrap();
    server.join();
    let msg = format!("{error:?}");
    assert!(!msg.contains("private") && !msg.contains("sensitive") && msg.contains("403"));
}

#[test]
fn malformed_headers_and_timeouts_fail_before_sending_secrets() {
    let home = TempDir::new().unwrap();
    for (flag, timeout, message) in [
        ("--header=SECRET", "30", "--header"),
        (
            "--header=Name: SECRET\nTest: unsafe",
            "30",
            "invalid header",
        ),
        ("--timeout=0", "30", "--timeout"),
        ("--header=Name: SECRET", "oops", "--timeout"),
    ] {
        let out = cli(
            &home,
            &["api", "GET", "/widgets", flag],
            &[("TIMEOUT", timeout)],
            "",
        );
        let error = String::from_utf8_lossy(&out.stderr);
        assert!(!out.status.success());
        assert!(
            error.contains(message) && !error.contains("SECRET"),
            "{error}"
        );
    }
}

#[test]
fn configure_respects_explicit_paths_and_xdg_home() {
    let home = TempDir::new().unwrap();
    let xdg = home.path().join("settings");
    let path = xdg.join(APP.bin_name).join("config.json");
    fs::create_dir_all(path.parent().unwrap()).unwrap();
    fs::write(&path, r#"{"default_account":"acme"}"#).unwrap();
    let out = std::process::Command::new(common::BIN)
        .args(["configure", "--url", "http://example.org"])
        .env_remove(common::var("CONFIG"))
        .env("HOME", home.path())
        .env("USERPROFILE", home.path())
        .env("XDG_CONFIG_HOME", &xdg)
        .output()
        .unwrap();
    assert!(out.status.success());
    let stored = fs::read_to_string(&path).unwrap();
    assert!(stored.contains("acme") && stored.contains("http://example.org"));
    let custom = home.path().join("product").join("cli.json");
    let out = cli(
        &home,
        &[
            "configure",
            "--config",
            custom.to_str().unwrap(),
            "--url",
            "http://example.com",
        ],
        &[("CONFIG", path.to_str().unwrap())],
        "",
    );
    assert!(out.status.success());
    assert!(
        fs::read_to_string(custom)
            .unwrap()
            .contains("http://example.com")
    );
    assert_eq!(stored, fs::read_to_string(path).unwrap());
}

#[test]
fn public_formatters_are_available_to_product_views() {
    let value = serde_json::json!({"items":["one","two"],"valid":true,"label":"Title"});
    assert_eq!(format::text(&value, &["label"]), "Title");
    assert_eq!(format::list(&value["items"]), "one, two");
    assert_eq!(format::yes_no(&value["valid"]), "yes");
    assert_eq!(format::format_bytes(Some(1500)), "1.5 KB");
    assert_eq!(
        format::table(&["Title"], &[vec!["value".into()]]),
        "Title\nvalue\n"
    );
}

#[test]
fn raw_requests_only_send_explicit_accounts() {
    for args in [
        vec!["api", "GET", "/accounts"],
        vec!["api", "GET", "/me", "--account=team"],
    ] {
        let (address, server) = serve(200, "application/json", "{}");
        let url = format!("http://{address}");
        let out = cli(
            &TempDir::new().unwrap(),
            &args,
            &[("URL", &url), ("API_KEY", "test"), ("ACCOUNT", "default")],
            "",
        );
        assert!(out.status.success());
        let request = server.join().to_lowercase();
        assert!(request.starts_with(&format!("get {}{} ", APP.api_prefix, args[2])));
        assert_eq!(request.contains("x-goodbase-account:"), args.len() == 4);
    }
}

#[test]
fn sdk_and_app_client_use_cli_transport_headers_scoping_and_redaction() {
    use goodbase_cli::{
        args::Args,
        client::{Client as CliClient, block_on},
        goodbase_client::{AccountClient, ApiError, BoxFuture, DataEnvelope},
    };
    use serde::Deserialize;

    #[derive(Debug, Deserialize, PartialEq, Eq)]
    struct Widget {
        id: String,
        name: String,
    }

    trait WidgetsExt {
        fn list_widgets(&self) -> BoxFuture<'_, Result<Vec<Widget>, ApiError>>;
    }

    impl WidgetsExt for AccountClient {
        fn list_widgets(&self) -> BoxFuture<'_, Result<Vec<Widget>, ApiError>> {
            Box::pin(async move {
                let envelope: DataEnvelope<Vec<Widget>> = self.get_json("/api/v1/widgets").await?;
                Ok(envelope.data)
            })
        }
    }

    let (address, server) = serve(
        200,
        "application/json",
        r#"{"data":[{"id":"w_1","name":"Sprocket"}]}"#,
    );
    let url = format!("http://{address}");
    let home = TempDir::new().unwrap();
    let cfg_path = home.path().join("cli.json");
    let write_cfg = |base_url: &str| {
        fs::write(
            &cfg_path,
            format!(
                r#"{{"default_account":"acme","default_env":"dev","environments":[{{"name":"dev","base_url":"{base_url}","api_key":"sk_super_secret"}}]}}"#
            ),
        )
        .unwrap();
    };
    write_cfg(&url);

    let argv: Vec<String> = [
        "--config",
        cfg_path.to_str().unwrap(),
        "--header",
        "X-Trace: trace-42",
    ]
    .into_iter()
    .map(String::from)
    .collect();
    let args = Args::parse(&argv);
    let cli_client = CliClient::new(&args).unwrap();
    let account_sdk = cli_client.account_client(&args).unwrap();
    let widgets = block_on(account_sdk.list_widgets()).unwrap();
    assert_eq!(
        widgets,
        vec![Widget {
            id: "w_1".to_string(),
            name: "Sprocket".to_string(),
        }]
    );

    let raw_request = server.join().to_lowercase();
    assert!(raw_request.starts_with("get /api/v1/widgets "));
    assert!(raw_request.contains("authorization: bearer sk_super_secret"));
    assert!(raw_request.contains("x-goodbase-account: acme"));
    assert!(raw_request.contains("x-trace: trace-42"));

    let (addr_sa, server_sa) = serve(200, "application/json", r#"{"data":[]}"#);
    fs::write(
        &cfg_path,
        format!(
            r#"{{"default_account":"acme","default_env":"dev","environments":[{{"name":"dev","base_url":"http://{addr_sa}","api_key":"sk_sa_secret"}}]}}"#
        ),
    )
    .unwrap();
    let bound = cli_client.account_client(&args).unwrap();
    assert_eq!(bound.account_slug(), None);
    block_on(bound.list_widgets()).unwrap();
    let raw_sa = server_sa.join().to_lowercase();
    assert!(raw_sa.contains("authorization: bearer sk_sa_secret"));
    assert!(!raw_sa.contains("x-goodbase-account:"));

    // User-scoped SDK endpoints omit X-Goodbase-Account even when called via AccountClient.
    let (addr2, server2) = serve(
        200,
        "application/json",
        r#"{"data":[{"id":"acc_1","slug":"acme","name":"Acme","role":"owner"}]}"#,
    );
    let url2 = format!("http://{addr2}");
    write_cfg(&url2);
    let sdk = cli_client.sdk_client(&args).unwrap();
    let accounts = block_on(sdk.accounts().list()).unwrap();
    assert_eq!(accounts.len(), 1);
    assert_eq!(accounts[0].slug, "acme");
    let raw_request2 = server2.join().to_lowercase();
    assert!(raw_request2.starts_with("get /api/v1/accounts "));
    assert!(!raw_request2.contains("x-goodbase-account:"));

    // Redirects are refused and secrets are redacted from transport errors.
    let (addr3, _server3) = serve(302, "text/plain", "redirect");
    let url3 = format!("http://{addr3}");
    write_cfg(&url3);
    let sdk3 = cli_client.sdk_client(&args).unwrap();
    let err = block_on(sdk3.accounts().list()).unwrap_err();
    match err {
        ApiError::Transport(msg) => {
            assert!(msg.contains("302 redirected"));
            assert!(!msg.contains("sk_super_secret"));
        }
        other => panic!("expected Transport redirect error, got {other:?}"),
    }

    let (addr4, server4) = serve(
        500,
        "application/json",
        r#"{"errors":{"detail":"upstream failed for sk_super_secret with trace-42"}}"#,
    );
    let url4 = format!("http://{addr4}");
    write_cfg(&url4);
    let sdk4 = cli_client.sdk_client(&args).unwrap();
    let err = block_on(sdk4.accounts().list()).unwrap_err();
    server4.join();
    match &err {
        ApiError::Http { status, detail } => {
            assert_eq!(*status, 500);
            assert!(detail.contains("[redacted]"), "{detail}");
            assert!(!detail.contains("sk_super_secret"), "{detail}");
            assert!(!detail.contains("trace-42"), "{detail}");
        }
        other => panic!("expected Http 500 error, got {other:?}"),
    }
    let rendered = format!("{err} / {err:?}");
    assert!(rendered.contains("[redacted]"), "{rendered}");
    assert!(!rendered.contains("sk_super_secret"), "{rendered}");
    assert!(!rendered.contains("trace-42"), "{rendered}");
}
