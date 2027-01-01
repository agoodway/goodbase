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
        &format!("x-runtime-deployment: {}", read.deployment),
        "x-runtime-reason: investigation",
        "cache-control: no-store",
        "accept: application/json",
    ] {
        assert!(headers.lines().any(|s| s == header));
    }
    assert_eq!(headers.matches("account").count(), 1);
    result
}

/// A response the Phoenix endpoint test checks against its real output.
fn shared(name: &str) -> Vec<u8> {
    let fixtures = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../contracts/fixtures/production");
    std::fs::read(fixtures.join(format!("{name}.json"))).unwrap()
}

#[test]
fn production_responses_match_the_phoenix_endpoint() {
    for op in [
        "nodes",
        "observations",
        "observation",
        "incidents",
        "incident",
        "operation-examples",
    ] {
        let body = shared(wire(op));
        let expected: Value = serde_json::from_slice(&body).unwrap();
        let mut argv = args("--production --env prod --deployment test --reason investigation");
        if op == "operation-examples" {
            argv.extend(args(
                "--operation members.invite --build build+1 --from 2026-06-01T12:00:00Z --to 2026-06-01T13:00:00Z",
            ));
        }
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

const BUILD: &str = "v1.2+sha:ab@ci-7_x";
const WINDOW: &str = "--env prod --deployment shop-prod --reason investigation --operation members.invite --build v1.2+sha:ab@ci-7_x --from 2026-12-13T14:00:00Z --to 2026-12-13T16:00:00Z";

fn operation_examples() -> Value {
    let mut body = envelope(
        "operation_examples",
        json!({
            "requested":["2026-12-13T14:00:00Z","2026-12-13T16:00:00Z"],
            "searchable":["2026-12-13T14:30:00.000001Z","2026-12-13T16:00:00Z"],
            "examples":[{
                "incident_id":INC,"release_id":"rel-1","action":"members.add","duration_us":940000,
                "operation":{"status":"complete","name":"members.invite","revision":1,"build_id":BUILD,
                    "duration_us":940001,"outcome":"rejected","completed_at":"2026-12-13T15:00:10.123456Z"}
            }]
        }),
    );
    body["schema"] = json!("runtime.operation_examples.v1");
    body["redaction"] = json!("prod-operation-v1");
    body
}

#[test]
fn operation_examples_send_one_encoded_get() {
    let encoded = "/operation-examples?operation=members.invite&revision=1&build=v1%2E2%2Bsha%3Aab%40ci-7_x&from=2026-12-13T14%3A00%3A00Z&to=2026-12-13T16%3A00%3A00Z";
    let mut body = operation_examples();
    body["next_cursor"] = json!("p_2");
    for (extra, query) in [
        ("", ""),
        (
            "--production --limit 25 --cursor=p_1",
            "&limit=25&cursor=p_1",
        ),
    ] {
        let argv = args(&format!("{WINDOW} {extra}"));
        let read = Read::parse("operation-examples", &argv).unwrap();
        let path = format!("{encoded}{query}");
        let reply = fixture(&read, 200, body.to_string(), &path).unwrap();
        assert_eq!(reply.envelope, body);
        for text in [
            INC,
            BUILD,
            "handler_us 940000  operation_us 940001  rejected",
            "expire",
            "runtime incident ID --production --env prod",
            "next_cursor p_2",
            "Next page",
        ] {
            assert!(reply.human.contains(text), "{text}");
        }
    }
}

#[test]
fn populated_operation_examples_page_over_http() {
    let window = "--env prod --deployment test --reason investigation --operation members.invite --build build+1 --from 2026-06-01T12:00:00Z --to 2026-06-01T13:00:00Z --limit 1";
    let path = "/operation-examples?operation=members.invite&revision=1&build=build%2B1&from=2026-06-01T12%3A00%3A00Z&to=2026-06-01T13%3A00%3A00Z&limit=1";
    let first: Value = serde_json::from_slice(&shared("operation_examples_page")).unwrap();
    let argv = args(window);
    let read = Read::parse("operation-examples", &argv).unwrap();
    let reply = fixture(&read, 200, first.to_string(), path).unwrap();
    assert_eq!(reply.envelope, first);
    let id = first["data"]["examples"][0]["incident_id"]
        .as_str()
        .unwrap();
    assert!(reply.human.contains(id));
    let cursor = reply.envelope["next_cursor"].as_str().unwrap();
    assert!(reply.human.contains(&format!("next_cursor {cursor}")));

    let mut last = first.clone();
    last["next_cursor"] = Value::Null;
    last["data"]["examples"][0]["incident_id"] = json!(INC);
    last["data"]["examples"][0]["operation"]["completed_at"] = json!("2026-06-01T12:59:20.123456Z");
    let argv = args(&format!("{window} --cursor {cursor}"));
    let read = Read::parse("operation-examples", &argv).unwrap();
    let path = format!("{path}&cursor={cursor}");
    let reply = fixture(&read, 200, last.to_string(), &path).unwrap();
    assert_eq!(reply.envelope, last);
    assert!(reply.human.contains(INC));
    assert!(!reply.human.contains("next_cursor"));
}

#[test]
fn operation_examples_search_any_build_unless_one_is_named() {
    let base = "--env prod --deployment shop-prod --reason investigation --operation orders.checkout --from 2026-12-13T14:00:00Z --to 2026-12-13T16:00:00Z";
    let span = "from=2026-12-13T14%3A00%3A00Z&to=2026-12-13T16%3A00%3A00Z";
    let mut body = operation_examples();
    let example = body["data"]["examples"][0].clone();
    for (build, outcome) in [("build-a", "rejected"), ("build-b", "accepted")] {
        let mut row = example.clone();
        row["operation"]["name"] = json!("orders.checkout");
        row["operation"]["revision"] = json!(2);
        row["operation"]["build_id"] = json!(build);
        row["operation"]["outcome"] = json!(outcome);
        body["data"]["examples"].as_array_mut().unwrap().push(row);
    }
    body["data"]["examples"].as_array_mut().unwrap().remove(0);

    let argv = args(&format!("{base} --revision 2"));
    let read = Read::parse("operation-examples", &argv).unwrap();
    let path = format!("/operation-examples?operation=orders.checkout&revision=2&{span}");
    let reply = fixture(&read, 200, body.to_string(), &path).unwrap();
    assert!(reply.human.contains("build build-a") && reply.human.contains("build build-b"));

    // The same rows break a search for one outcome, or for the default revision.
    let argv = args(&format!("{base} --revision 2 --outcome accepted"));
    let read = Read::parse("operation-examples", &argv).unwrap();
    assert!(response::render(&read, body.to_string().as_bytes()).is_none());
    body["data"]["examples"].as_array_mut().unwrap().remove(0);
    let path =
        format!("/operation-examples?operation=orders.checkout&revision=2&outcome=accepted&{span}");
    fixture(&read, 200, body.to_string(), &path).unwrap();
    let argv = args(base);
    let read = Read::parse("operation-examples", &argv).unwrap();
    assert!(response::render(&read, body.to_string().as_bytes()).is_none());
}

#[test]
fn operation_example_filters_are_checked_before_sign_in() {
    let refused = |flags: &str| {
        matches!(
            run_with("operation-examples", &args(flags), |_, _| panic!(
                "unexpected credential resolution"
            )),
            Err(Failure::Invalid)
        )
    };
    for required in [
        "--env prod",
        "--deployment shop-prod",
        "--reason investigation",
        "--operation members.invite",
        "--from 2026-12-13T14:00:00Z",
        "--to 2026-12-13T16:00:00Z",
    ] {
        assert!(refused(&WINDOW.replace(required, "")), "{required}");
    }
    for extra in [
        "--limit 0",
        "--limit 26",
        "--cursor a&b",
        "--cursor a.b",
        "--operation Other",
        "--operation a..b",
        "--revision 0",
        "--revision 01",
        "--revision 2147483648",
        "--outcome other",
        "--action save",
        "--node x",
        "--worktree .",
        "--account ../other",
        INC,
    ] {
        assert!(refused(&format!("{WINDOW} {extra}")), "{extra}");
    }
    for reason in ["incident", "verification"] {
        assert!(
            refused(&WINDOW.replace("investigation", reason)),
            "{reason}"
        );
    }
    for build in ["unknown", "a/b", "a%2Bb", "é", &"a".repeat(129)] {
        assert!(refused(&WINDOW.replace(BUILD, build)), "{build}");
    }
    for from in [
        "2026-12-13T16:00:00Z",
        "2026-12-13T17:00:00Z",
        "2026-12-06T15:59:00Z",
        "2026-12-13T14:00:01Z",
        "2026-12-13T14:00:00.000Z",
        "2026-12-13T14:00:00+00:00",
        "2026-12-13t14:00:00Z",
        "2026-12-13T14:00Z",
        "2026-02-30T14:00:00Z",
    ] {
        assert!(
            refused(&WINDOW.replace("2026-12-13T14:00:00Z", from)),
            "{from}"
        );
    }
    let week = WINDOW.replace("2026-12-13T14:00:00Z", "2026-12-06T16:00:00Z");
    assert!(Read::parse("operation-examples", &args(&week)).is_some());
    let now = DateTime::<Utc>::from(SystemTime::now());
    let minute = |offset| {
        (now + chrono::TimeDelta::minutes(offset))
            .format("%Y-%m-%dT%H:%M:00Z")
            .to_string()
    };
    assert!(refused(
        &WINDOW
            .replace("2026-12-13T14:00:00Z", &minute(-5))
            .replace("2026-12-13T16:00:00Z", &minute(2))
    ));
}

#[test]
fn operation_examples_reject_anything_outside_the_contract() {
    let argv = args(WINDOW);
    let read = Read::parse("operation-examples", &argv).unwrap();
    let valid = operation_examples();
    let accepted = |body: &Value| response::render(&read, body.to_string().as_bytes()).is_some();
    assert!(accepted(&valid));
    for (pointer, value) in [
        ("/operation", json!("operation-examples")),
        ("/schema", json!("runtime.production.v1")),
        ("/redaction", json!("prod-v1")),
        ("/runtime_id", json!(NODE)),
        ("/coverage/scope", json!("production_directory")),
        ("/data/requested/0", json!("2026-12-13T14:01:00Z")),
        ("/data/requested/1", Value::Null),
        ("/data/searchable", Value::Null),
        ("/data/searchable/0", json!("2026-12-13T13:59:59Z")),
        ("/data/searchable/0", json!("2026-12-13T16:00:00Z")),
        ("/data/searchable/1", json!("2026-12-13T16:00:01Z")),
        ("/data/examples", Value::Null),
        ("/data/examples/0/incident_id", json!(OBS)),
        ("/data/examples/0/release_id", json!("a b")),
        ("/data/examples/0/action", json!("save\u{1b}[0m")),
        ("/data/examples/0/duration_us", Value::Null),
        ("/data/examples/0/duration_us", json!(1.5)),
        ("/data/examples/0/duration_us", json!(939999)),
        ("/data/examples/0/duration_us", json!(86_400_000_001_u64)),
        ("/data/examples/0/operation", json!({"status":"incomplete"})),
        ("/data/examples/0/operation/status", json!("ambiguous")),
        ("/data/examples/0/operation/name", json!("members.remove")),
        ("/data/examples/0/operation/revision", json!(2)),
        ("/data/examples/0/operation/build_id", json!("other")),
        ("/data/examples/0/operation/outcome", json!("SECRET")),
        (
            "/data/examples/0/operation/completed_at",
            json!("2026-12-13T15:00:10Z"),
        ),
        (
            "/data/examples/0/operation/completed_at",
            json!("2026-12-13T14:30:00.000000Z"),
        ),
        (
            "/data/examples/0/operation/completed_at",
            json!("2026-12-13T16:00:00.000000Z"),
        ),
    ] {
        let mut body = valid.clone();
        *body.pointer_mut(pointer).unwrap() = value;
        assert!(!accepted(&body), "{pointer}");
    }
    for pointer in [
        "",
        "/data",
        "/data/examples/0",
        "/data/examples/0/operation",
    ] {
        let mut body = valid.clone();
        body.pointer_mut(pointer).unwrap()["email"] = json!("SECRET");
        assert!(!accepted(&body), "{pointer}");
    }
    for (pointer, keys) in [
        ("/data", &["requested", "searchable", "examples"][..]),
        (
            "/data/examples/0",
            &[
                "incident_id",
                "release_id",
                "action",
                "duration_us",
                "operation",
            ],
        ),
        (
            "/data/examples/0/operation",
            &[
                "status",
                "name",
                "revision",
                "build_id",
                "duration_us",
                "outcome",
                "completed_at",
            ],
        ),
    ] {
        for key in keys {
            let mut body = valid.clone();
            let object = body.pointer_mut(pointer).unwrap().as_object_mut().unwrap();
            object.remove(*key).unwrap();
            assert!(!accepted(&body), "{pointer}/{key}");
        }
    }
    let mut body = valid.clone();
    body["data"]["examples"] = json!(vec![valid["data"]["examples"][0].clone(); 11]);
    assert!(!accepted(&body));
}

#[test]
fn empty_operation_examples_report_expiry_and_gaps() {
    let argv = args(WINDOW);
    let read = Read::parse("operation-examples", &argv).unwrap();
    let mut body = operation_examples();
    body["data"]["searchable"] = Value::Null;
    body["data"]["examples"] = json!([]);
    body["status"] = json!("partial");
    body["coverage"]["complete"] = json!(false);
    body["coverage"]["gaps"] = json!([{"code":"expired","source":null,"omitted":null}]);
    let reply = response::render(&read, body.to_string().as_bytes()).unwrap();
    assert_eq!(reply.envelope, body);
    for text in [
        "No retained examples for this account and window.",
        "expire",
        "gap expired",
        "examples may be missing",
    ] {
        assert!(reply.human.contains(text), "{text}");
    }
    assert!(!reply.human.contains("runtime incident ID"));
}

#[test]
fn operation_example_failures_keep_their_contract() {
    let reply = error("operation-examples", "forbidden", Instant::now());
    assert_eq!(reply.envelope["operation"], "operation_examples");
    assert_eq!(reply.envelope["schema"], "runtime.operation_examples.v1");
    assert_eq!(reply.envelope["redaction"], "prod-operation-v1");
    assert_eq!(reply.envelope["coverage"]["scope"], "production_incident");
}
