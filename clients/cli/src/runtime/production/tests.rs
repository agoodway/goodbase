use super::*;
use crate::config::{Config, Environment, Login, StoredLogin};
use serde_json::Value;
use std::{
    io::{BufRead, BufReader, Write},
    net::TcpListener,
    thread,
};

const NODE: &str = "ri_12345678901234567890123456789012";
const OBS: &str = "obs_11111111111111111111111111111111_22222222222222222222222222222222";
const INC: &str = "inc_33333333333333333333333333333333";
const OCC: &str = "00000000-0000-4000-8000-000000000001";
const AT: &str = "2026-12-13T15:00:10.123Z";
const FLAGS: &str = "--production --env=prod --deployment shop-prod --reason investigation --json";

fn args(flags: &str) -> Vec<String> {
    flags.split_ascii_whitespace().map(String::from).collect()
}

#[test]
fn validates_before_credential_resolution() {
    let check = |op: &str, args: &[String]| {
        run_with(op, args, |_, _| panic!("unexpected credential resolution"))
    };
    for required in [
        "--production",
        "--env=prod",
        "--deployment shop-prod",
        "--reason investigation",
    ] {
        assert!(matches!(
            check("nodes", &args(&FLAGS.replace(required, ""))),
            Err(Failure::Invalid)
        ));
    }
    for (op, extra) in [
        ("overview", ""),
        ("nodes", "--target local"),
        ("nodes", "--worktree ."),
        ("nodes", "--instance x"),
        ("nodes", "--timeout-ms=500"),
        ("nodes", "--env=other"),
        ("nodes", "--config personal"),
        ("nodes", "--url=https://other"),
        ("nodes", "--account=../other"),
        ("nodes", "--account a --account b"),
        ("nodes", "--api-key other"),
        ("nodes", "--header=Authorization:other"),
        ("nodes", "--header X-Runtime-Deployment:other"),
        ("nodes", "--production"),
        ("nodes", "--json=true"),
        ("nodes", "--action save"),
        ("nodes", "--limit 0"),
        ("nodes", "--limit 01"),
        ("nodes", "--limit 26"),
        ("nodes", "--cursor=x&limit=99"),
        ("nodes", "--cursor=a.b-C"),
        ("observations", ""),
        ("observations", "--node host"),
        ("observation", OBS),
        ("incidents", "--node *"),
        ("incidents", "--action *"),
        ("incidents", "--occurrence recent"),
        ("incident", "inc_../private"),
        ("incident", ""),
        ("incidents", "--query foo"),
        ("incidents", "--cursor --limit"),
        ("incidents", "--cursor --header"),
        ("incidents", "--cursor --node"),
        ("incidents", "--cursor --json"),
        ("incidents", "--cursor=x&limit=99"),
    ] {
        assert!(
            matches!(
                check(op, &args(&format!("{FLAGS} {extra}"))),
                Err(Failure::Invalid)
            ),
            "{op} {extra}"
        );
    }
    for bad in [
        FLAGS.replace("investigation", "free"),
        FLAGS.replace("shop-prod", "*"),
        FLAGS.replace("shop-prod", "shop\r\nx"),
        format!("{FLAGS} --cursor={}", "a".repeat(2049)),
    ] {
        assert!(Read::parse("nodes", &args(&bad)).is_none());
    }
}

#[test]
fn configuration_failure_uses_the_production_scope() {
    let argv = args(&format!("{FLAGS} --node={NODE} --account shop"));
    let result = run_with("observations", &argv, |name, account| {
        assert_eq!((name, account), ("prod", Some("shop")));
        Err("configuration")
    })
    .unwrap();
    assert_eq!(result.envelope["coverage"]["scope"], "production_node");
    assert_eq!(result.envelope["error"]["code"], "configuration");
    assert_eq!(result.envelope["ok"], false);
    assert!(!result.envelope.to_string().contains(NODE));
}

fn stored(origin: &str) -> Config {
    Config {
        default_env: Some("ignored".into()),
        default_account: None,
        environments: Some(vec![Environment {
            name: "prod".into(),
            base_url: Some(origin.into()),
            api_key: Some("sk_never_used".into()),
            oauth: Some(Login {
                base_url: origin.trim_end_matches('/').into(),
                client_id: "client".into(),
                access_token: "fake_fixture".into(),
                refresh_token: None,
                expires_at: u64::MAX,
                scopes: vec!["api:read".into()],
                grant_id: Some("grant".into()),
                account: Some("tenant".into()),
            }),
            oauth_client: None,
        }]),
    }
}

#[test]
fn one_named_environment_without_overrides() {
    for key in [
        "ACCOUNT",
        "CONFIG",
        "URL",
        "HEADER",
        "TIMEOUT",
        "API_KEY",
        "CLIENT_ID",
        "CLIENT_SECRET",
    ] {
        assert!(Target::select("prod", |k| k == key, || panic!("read credentials")).is_none());
    }
    let good = "https://example.invalid:443/";
    let select = |cfg| Target::select("prod", |_| false, || Some(("config".into(), cfg)));
    let chosen: StoredLogin = select(stored(good)).unwrap();
    let target = Target::new(&chosen, "fake_fixture", "tenant").unwrap();
    assert_eq!(target.origin, "https://example.invalid:443");
    assert_eq!(target.account, "tenant");
    assert!(target.auth.is_sensitive());
    assert_eq!(target.auth, "Bearer fake_fixture");
    assert!(Target::new(&chosen, "fake\r\nAccount: other", "tenant").is_none());
    assert!(Target::new(&chosen, &"a".repeat(513), "tenant").is_none());
    for origin in [
        "http://example.invalid",
        "https://user@example.invalid",
        "https://example.invalid?x",
        "https://example.invalid#x",
        "https://example.invalid/path",
        "https://example.invalid:65536",
        "https://example.invalid:0",
        "https://example.invalid:bad",
        "https://example.invalid\\@other",
    ] {
        assert!(select(stored(origin)).is_none(), "{origin}");
    }
    let mut cfg = stored(good);
    cfg.default_account = Some("tenant".into());
    assert!(select(cfg).is_none());
    let mut cfg = stored(good);
    let rows = cfg.environments.as_mut().unwrap();
    rows.push(rows[0].clone());
    assert!(select(cfg).is_none());
    assert!(
        Target::select(
            "unknown",
            |_| false,
            || Some(("config".into(), stored(good)))
        )
        .is_none()
    );
}

#[test]
fn only_a_read_only_sign_in_is_used() {
    let refused = |change: fn(&mut Environment)| {
        let mut cfg = stored("https://example.invalid");
        change(&mut cfg.environments.as_mut().unwrap()[0]);
        Target::select("prod", |_| false, || Some(("config".into(), cfg))).is_none()
    };
    assert!(!refused(|_| ()));
    // The stored API key is never a substitute.
    assert!(refused(|env| env.oauth = None));
    for scopes in [
        &[][..],
        &["api:write"],
        &["api:read", "api:write"],
        &["api:write", "api:read"],
    ] {
        let mut cfg = stored("https://example.invalid");
        let env = &mut cfg.environments.as_mut().unwrap()[0];
        env.oauth.as_mut().unwrap().scopes = scopes.iter().map(|s| s.to_string()).collect();
        assert!(
            Target::select("prod", |_| false, || Some(("config".into(), cfg))).is_none(),
            "{scopes:?}"
        );
    }
    assert!(refused(|env| {
        env.oauth.as_mut().unwrap().base_url = "https://elsewhere.invalid".into()
    }));
}

#[test]
fn a_named_account_replaces_the_one_from_the_sign_in() {
    let chosen = |own: Option<&str>, named| {
        let mut cfg = stored("https://example.invalid");
        let env = &mut cfg.environments.as_mut().unwrap()[0];
        env.oauth.as_mut().unwrap().account = own.map(str::to_owned);
        let login = Target::select("prod", |_| false, || Some(("config".into(), cfg))).unwrap();
        Target::account(&login, named).map(str::to_owned)
    };
    assert_eq!(chosen(Some("tenant"), None).as_deref(), Some("tenant"));
    assert_eq!(
        chosen(Some("tenant"), Some("shop")).as_deref(),
        Some("shop")
    );
    assert_eq!(chosen(None, Some("shop")).as_deref(), Some("shop"));
    assert_eq!(chosen(None, None), None);
    assert_eq!(chosen(Some("a\r\nX: y"), None), None);
}

fn envelope(op: &str, data: Value) -> Value {
    json!({
        "version":1,"profile":"production","schema":"runtime.production.v1",
        "redaction":"prod-v1","operation":op,"deployment":"shop-prod","worktree_id":null,
        "runtime_id":matches!(op,"observations"|"observation").then_some(NODE),
        "request_id":"req_0123456789abcdef0123456789abcdef",
        "ok":true,"error":null,"status":"complete","captured_at":AT,"as_of":AT,"duration_ms":12,
        "coverage":{"scope":scope(op),"complete":true,"truncated":false,"gaps":[]},
        "omitted":["sql","params","assigns"],"next_cursor":null,"data":data
    })
}

fn observation() -> Value {
    json!({"runtime_id":NODE,"observation_id":OBS,"release_id":"rel-1","action":"orders.save",
        "duration_us":940000,"db":{"observed_queries":9,"top_shape":"q_4","top_count":7,"query_time_us":710000,"query_samples":9}})
}
fn incident() -> Value {
    let mut row = observation();
    row["incident_id"] = json!(INC);
    row["rule_id"] = json!("save-v1");
    row["triggered_at"] = json!(AT);
    row["attachment"] = json!({"state":"linked","occurrence_id":OCC});
    row
}

fn fixture(read: &Read, status: u16, body: String, expected: &str) -> Result<Reply, &'static str> {
    let server = TcpListener::bind("127.0.0.1:0").unwrap();
    let origin = format!("http://{}", server.local_addr().unwrap());
    let target = Target {
        origin: origin.clone(),
        account: "tenant".parse().unwrap(),
        auth: "Bearer fake_fixture".parse().unwrap(),
    };
    let handler = thread::spawn(move || {
        let (mut socket, _) = server.accept().unwrap();
        socket.set_read_timeout(Some(DEADLINE)).unwrap();
        let request = BufReader::new(&socket)
            .lines()
            .map(Result::unwrap)
            .take_while(|s| !s.is_empty())
            .collect::<Vec<_>>();
        write!(socket,"HTTP/1.1 {status} Fixture\r\nLocation: {origin}/redirect\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",body.len()).unwrap();
        request
    });
    let agent = config(DEADLINE).https_only(false).build().new_agent();
    let result = exchange(&agent, &target, read);
    let request = handler.join().unwrap();
    assert_eq!(
        request[0],
        format!("GET /api/v1/runtime/production{expected} HTTP/1.1")
    );
    let headers = request[1..].join("\n").to_ascii_lowercase();
    for header in [
        "authorization: bearer fake_fixture",
        "x-goodbase-account: tenant",
        "x-runtime-deployment: shop-prod",
        "x-runtime-reason: investigation",
        "cache-control: no-store",
        "accept: application/json",
    ] {
        assert!(headers.lines().any(|s| s == header));
    }
    assert_eq!(headers.matches("account").count(), 1);
    result
}

#[test]
fn production_responses_match_the_phoenix_endpoint() {
    let fixtures = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../contracts/fixtures/production");
    for op in [
        "nodes",
        "observations",
        "observation",
        "incidents",
        "incident",
    ] {
        let body = std::fs::read(fixtures.join(format!("{op}.json"))).unwrap();
        let expected: Value = serde_json::from_slice(&body).unwrap();
        let mut argv = args("--production --env prod --deployment test --reason investigation");
        if let Some(node) = expected["runtime_id"].as_str() {
            argv.push(format!("--node={node}"));
        }
        if matches!(op, "incident" | "observation") {
            argv.push(
                expected["data"][format!("{op}_id")]
                    .as_str()
                    .unwrap()
                    .to_owned(),
            );
        }
        let read = Read::parse(op, &argv).unwrap();
        let reply = response::render(&read, &body).unwrap_or_else(|| panic!("{op}"));
        assert_eq!(reply.envelope, expected);
    }
}

#[test]
fn five_exact_gets_and_projected_output() {
    let mut detail = incident();
    detail["events"] = json!([{"event_id":"ev_11111111111111111111111111111111","kind":"lv.event","phase":"stop","seq":"11","at":AT,"duration_us":940000}]);
    for (op, flags, path, data, expected) in [
        (
            "nodes",
            "--limit=25".into(),
            "/nodes?limit=25".into(),
            json!({"nodes":[{"runtime_id":NODE,"release_id":"rel-1","last_seen":AT}]}),
            NODE,
        ),
        (
            "observations",
            format!("--node {NODE} --action orders.save --cursor --a_b-C"),
            format!("/nodes/{NODE}/observations?action=orders.save&cursor=--a_b-C"),
            json!({"observations":[observation()]}),
            OBS,
        ),
        (
            "observation",
            format!("{OBS} --node={NODE}"),
            format!("/nodes/{NODE}/observations/{OBS}"),
            observation(),
            "shape q_4  count 7",
        ),
        (
            "incidents",
            format!("--occurrence {OCC} --action=orders.save"),
            format!("/incidents?action=orders.save&occurrence={OCC}"),
            json!({"incidents":[incident()]}),
            OCC,
        ),
        (
            "incident",
            INC.to_owned(),
            format!("/incidents/{INC}"),
            detail,
            "lv.event stop",
        ),
    ] {
        let argv = args(&format!("{flags} {FLAGS}"));
        let read = Read::parse(op, &argv).unwrap();
        let body = envelope(op, data);
        let reply = fixture(&read, 200, body.to_string(), &path).unwrap();
        assert_eq!(reply.envelope, body);
        assert!(reply.human.contains(expected));
        assert!(!reply.human.contains("fake_fixture"));
    }
}

#[test]
fn partial_empty_page_and_unknown_counts_are_preserved() {
    let argv = args(FLAGS);
    let read = Read::parse("incidents", &argv).unwrap();
    let mut body = envelope(
        "incidents",
        json!({"incidents":[],"suppression":{"count":null}}),
    );
    body["status"] = json!("partial");
    body["next_cursor"] = json!("p_2");
    body["coverage"] = json!({"scope":"production_incident","complete":false,"truncated":true,
        "gaps":[{"code":"event_limit","source":"detail","omitted":null}],"sources":{"db":"partial","trace":"disabled"}});
    let reply = response::render(&read, body.to_string().as_bytes()).unwrap();
    assert_eq!(reply.envelope, body);
    for s in ["partial", "event_limit", "unknown", "p_2"] {
        assert!(reply.human.contains(s));
    }
}

#[test]
fn rejects_mismatches_and_unprojected_data() {
    let argv = args(&format!("{FLAGS} {INC}"));
    let read = Read::parse("incident", &argv).unwrap();
    let valid = envelope("incident", incident());
    for (pointer, value) in [
        ("/worktree_id", json!("wt_secret")),
        ("/runtime_id", json!(NODE)),
        ("/profile", json!("dev_local")),
        ("/deployment", json!("other")),
        ("/operation", json!("nodes")),
        ("/coverage/scope", json!("production_node")),
        (
            "/data/incident_id",
            json!("inc_44444444444444444444444444444444"),
        ),
        ("/data/action", json!("orders\u{1b}[0m")),
        ("/data/db/top_shape", json!("PRIVATE_SQL")),
        ("/data/db/query_samples", json!(8)),
        ("/data/db/query_samples", json!(10)),
        ("/data/db/query_samples", Value::Null),
        ("/data/attachment/state", json!("removed")),
        ("/next_cursor", json!("secret")),
    ] {
        let mut body = valid.clone();
        *body.pointer_mut(pointer).unwrap() = value;
        assert!(
            response::render(&read, body.to_string().as_bytes()).is_none(),
            "{pointer}"
        );
    }
    let mut body = valid.clone();
    body["data"]["db"]["sql"] = json!("PRIVATE_SQL");
    assert!(response::render(&read, body.to_string().as_bytes()).is_none());
    let duplicate = valid.to_string().replacen('{', "{\"version\":1,", 1);
    assert!(response::render(&read, duplicate.as_bytes()).is_none());
    let argv = args(&format!(
        "{FLAGS} --node={NODE} --limit 1 --action orders.save"
    ));
    let read = Read::parse("observations", &argv).unwrap();
    let mut page = envelope(
        "observations",
        json!({"observations":[observation(),observation()]}),
    );
    assert!(response::render(&read, page.to_string().as_bytes()).is_none());
    page["data"]["observations"] = json!([observation()]);
    for (pointer, value) in [
        ("/runtime_id", "ri_00000000000000000000000000000000"),
        (
            "/data/observations/0/runtime_id",
            "ri_00000000000000000000000000000000",
        ),
        ("/data/observations/0/action", "other"),
    ] {
        let mut bad = page.clone();
        *bad.pointer_mut(pointer).unwrap() = json!(value);
        assert!(response::render(&read, bad.to_string().as_bytes()).is_none());
    }
}

#[test]
fn no_redirects_or_diagnostic_disclosure() {
    let policy = config(DEADLINE).build();
    assert!(policy.https_only());
    assert!(!policy.tls_config().disable_verification());
    assert!(policy.proxy().is_none());
    assert_eq!(policy.max_redirects(), 0);
    let argv = args(FLAGS);
    let read = Read::parse("nodes", &argv).unwrap();
    for (status, code) in [
        (302, "protocol_error"),
        (307, "protocol_error"),
        (401, "unauthenticated"),
        (403, "forbidden"),
        (404, "not_found"),
        (409, "incompatible_version"),
        (429, "rate_limited"),
        (503, "audit_unavailable"),
        (504, "deadline"),
        (200, "protocol_error"),
    ] {
        let body = json!({"error":{"code":"audit_unavailable","message":"SECRET"},"data":"SECRET"});
        let failed = fixture(&read, status, body.to_string(), "/nodes")
            .err()
            .unwrap();
        assert_eq!(failed, code);
        let reply = error("nodes", failed, Instant::now());
        assert!(!reply.envelope.to_string().contains("SECRET"));
        assert!(!reply.human.contains("SECRET"));
        assert!(reply.envelope["data"].is_null());
        assert_eq!(reply.envelope["ok"], false);
    }
    let mut body = envelope("nodes", json!({"nodes":[]})).to_string();
    body.push_str(&" ".repeat(MAX_BYTES as usize - body.len()));
    assert!(fixture(&read, 200, body.clone(), "/nodes").is_ok());
    body.push(' ');
    assert_eq!(
        fixture(&read, 200, body, "/nodes").err(),
        Some("protocol_error")
    );
}

#[test]
fn reverse_lookup_requires_the_selected_link_and_no_live_identity() {
    let argv = args(&format!("{FLAGS} --occurrence={OCC}"));
    let read = Read::parse("incidents", &argv).unwrap();
    let mut body = envelope("incidents", json!({"incidents":[incident()]}));
    for attachment in [
        json!({"state":"linked","occurrence_id":"00000000-0000-4000-8000-000000000002"}),
        json!({"state":"unavailable"}),
        json!({"state":"removed","occurrence_id":OCC}),
    ] {
        body["data"]["incidents"][0]["attachment"] = attachment;
        assert!(response::render(&read, body.to_string().as_bytes()).is_none());
    }
    let mut detail = incident();
    detail["attachment"] = json!({"state":"unavailable"});
    let body = envelope("incident", detail);
    let argv = args(&format!("{FLAGS} {INC}"));
    let read = Read::parse("incident", &argv).unwrap();
    let reply = response::render(&read, body.to_string().as_bytes()).unwrap();
    assert!(reply.human.contains("unavailable"));
    assert!(!reply.human.contains(OCC));
}

#[test]
fn missing_sources_never_become_zero_and_trace_is_disabled() {
    let argv = args(&format!("{FLAGS} {OBS} --node {NODE}"));
    let read = Read::parse("observation", &argv).unwrap();
    let mut body = envelope("observation", observation());
    body["status"] = json!("partial");
    body["coverage"] = json!({"scope":"production_node","complete":false,"truncated":false,
        "sources":{"db":"unavailable","trace":"disabled"},"gaps":[{"code":"unavailable","source":"db"}]});
    body["data"]["db"] = json!({"observed_queries":null,"query_time_us":null});
    let reply = response::render(&read, body.to_string().as_bytes()).unwrap();
    assert!(reply.human.contains("queries unknown"));
    assert!(reply.human.contains("db unavailable"));
    body["coverage"]["sources"]["trace"] = json!("complete");
    assert!(response::render(&read, body.to_string().as_bytes()).is_none());
}

#[test]
fn timing_sums_require_the_entire_observed_population() {
    let argv = args(&format!("{FLAGS} {OBS} --node {NODE}"));
    let read = Read::parse("observation", &argv).unwrap();
    let mut body = envelope("observation", observation());
    body["data"]["db"] = json!({
        "observed_queries": 3,
        "query_samples": 3, "query_time_us": 100,
        "total_samples": 3, "total_time_us": 120,
        "queue_samples": 2, "queue_time_us": null,
        "decode_samples": 0, "decode_time_us": null
    });
    let reply = response::render(&read, body.to_string().as_bytes()).unwrap();
    for line in [
        "query_time_us 100  samples 3/3",
        "total_time_us 120  samples 3/3",
        "queue_time_us unknown  samples 2/3",
        "decode_time_us unknown  samples 0/3",
    ] {
        assert!(reply.human.contains(line));
    }
    for component in ["query", "total", "queue", "decode"] {
        let mut incomplete = body.clone();
        incomplete["data"]["db"][format!("{component}_samples")] = json!(2);
        incomplete["data"]["db"][format!("{component}_time_us")] = json!(1);
        assert!(response::render(&read, incomplete.to_string().as_bytes()).is_none());
    }
}

#[test]
fn a_rejected_sign_in_says_how_to_sign_in_again() {
    let reply = error("nodes", "unauthenticated", Instant::now());
    assert!(
        reply
            .human
            .contains("login --scopes api:read with the same --env")
    );
    assert_eq!(reply.envelope["error"]["message"], reply.human);
}

/// Renews an expired sign-in against a server that gives `answer` to the token
/// request. Returns the result and the stored refresh token.
fn renew(answer: Option<(u16, Value)>) -> (Result<Target, &'static str>, String) {
    let server = TcpListener::bind("127.0.0.1:0").unwrap();
    let origin = format!("http://{}", server.local_addr().unwrap());
    let metadata = json!({
        "issuer": origin,
        "authorization_endpoint": format!("{origin}/authorize"),
        "token_endpoint": format!("{origin}/token"),
        "revocation_endpoint": format!("{origin}/revoke"),
        "code_challenge_methods_supported": ["S256"],
    });
    let handler = thread::spawn(move || {
        for reply in [Some((200, metadata)), answer] {
            let (mut socket, _) = server.accept().unwrap();
            let mut reader = BufReader::new(&socket);
            let mut length = 0;
            loop {
                let mut line = String::new();
                reader.read_line(&mut line).unwrap();
                if line.trim().is_empty() {
                    break;
                }
                if let Some(value) = line.to_ascii_lowercase().strip_prefix("content-length:") {
                    length = value.trim().parse().unwrap();
                }
            }
            std::io::Read::read_exact(&mut reader, &mut vec![0; length]).unwrap();
            let Some((status, body)) = reply else { return };
            let body = body.to_string();
            write!(
                socket,
                "HTTP/1.1 {status} X\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                body.len()
            )
            .unwrap();
        }
    });
    let home = tempfile::tempdir().unwrap();
    let path = home.path().join("config.json");
    let mut cfg = stored(&origin);
    let login = cfg.environments.as_mut().unwrap()[0]
        .oauth
        .as_mut()
        .unwrap();
    login.expires_at = 0;
    login.refresh_token = Some("refresh_old".into());
    let expired = StoredLogin {
        path: path.clone(),
        env: "prod".into(),
        login: login.clone(),
    };
    cfg.save_at(&path).unwrap();
    let agent = config(DEADLINE).https_only(false).build().new_agent();
    let http = crate::oauth::Http::new(agent, Default::default());
    let target = Target::sign_in(&http, &expired, "shop");
    handler.join().unwrap();
    let saved = Config::load_at(&path).unwrap();
    let login = saved.get("prod").unwrap().oauth.as_ref().unwrap();
    (target, login.refresh_token.clone().unwrap())
}

#[test]
fn an_expired_sign_in_is_renewed_before_a_read() {
    let tokens = json!({
        "token_type": "bearer", "access_token": "access_new", "refresh_token": "refresh_new",
        "expires_in": 3600, "scope": "api:read"
    });
    let (target, refresh) = renew(Some((200, tokens)));
    let target = target.unwrap_or_else(|code| panic!("{code}"));
    assert_eq!(target.auth, "Bearer access_new");
    assert_eq!(target.account, "shop");
    assert_eq!(refresh, "refresh_new");
    for (answer, code) in [
        (
            Some((400, json!({"error": "invalid_grant"}))),
            "unauthenticated",
        ),
        (
            Some((503, json!({"error": "server_error"}))),
            "transport_error",
        ),
        (None, "transport_error"),
    ] {
        let (target, refresh) = renew(answer);
        assert_eq!(target.err(), Some(code));
        assert_eq!(refresh, "refresh_old");
    }
}
