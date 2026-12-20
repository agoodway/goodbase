//! `login`, `logout` and token renewal against a server that behaves like the
//! app's: exact issuer, single-use refresh tokens, and no unknown clients.

mod common;

use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
use common::{config_file, stock_binary, stock_cli as cli, var};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::{
    collections::HashMap,
    fs,
    io::{BufRead, BufReader, Read, Write},
    net::{SocketAddr, TcpListener, TcpStream},
    process::{Child, Command, Output, Stdio},
    sync::{Arc, Mutex},
    thread,
    time::{Duration, SystemTime, UNIX_EPOCH},
};
use tempfile::TempDir;

const SHARED: &str = "11111111-1111-4111-8111-111111111111";
const GRANT: &str = "0193a000-0000-7000-8000-000000000001";

#[derive(Clone, Debug)]
struct Seen {
    method: String,
    path: String,
    headers: String,
    body: String,
}

impl Seen {
    fn header(&self, name: &str) -> Option<&str> {
        self.headers
            .lines()
            .filter_map(|line| line.split_once(": "))
            .find(|(key, _)| key.eq_ignore_ascii_case(name))
            .map(|(_, value)| value)
    }
    fn form(&self) -> HashMap<String, String> {
        pairs(&self.body)
    }
}

struct State {
    seen: Vec<Seen>,
    answers: HashMap<String, (u16, Value)>,
    clients: Vec<String>,
    /// The code challenge of the code that may be exchanged.
    challenge: String,
    refresh: String,
    issued: usize,
    accounts: Vec<&'static str>,
    pause: Duration,
}

#[derive(Clone)]
struct Fake {
    url: String,
    state: Arc<Mutex<State>>,
}

impl Fake {
    fn new() -> Self {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let fake = Self {
            url: format!("http://{}", listener.local_addr().unwrap()),
            state: Arc::new(Mutex::new(State {
                seen: Vec::new(),
                answers: HashMap::new(),
                clients: vec![SHARED.into()],
                challenge: String::new(),
                refresh: String::new(),
                issued: 0,
                accounts: vec!["acme"],
                pause: Duration::ZERO,
            })),
        };
        let server = fake.clone();
        thread::spawn(move || {
            for stream in listener.incoming().flatten() {
                let server = server.clone();
                thread::spawn(move || server.serve(stream));
            }
        });
        fake
    }

    fn with(&self, change: impl FnOnce(&mut State)) {
        change(&mut self.state.lock().unwrap());
    }
    fn answer(&self, path: &str, status: u16, body: Value) {
        self.with(|s| {
            s.answers.insert(path.into(), (status, body));
        });
    }
    fn seen(&self, path: &str) -> Vec<Seen> {
        let state = self.state.lock().unwrap();
        state
            .seen
            .iter()
            .filter(|s| s.path == path)
            .cloned()
            .collect()
    }
    fn grants(&self, kind: &str) -> Vec<HashMap<String, String>> {
        self.seen("/oauth/token")
            .iter()
            .map(Seen::form)
            .filter(|f| f["grant_type"] == kind && f.get("code").is_none_or(|c| c == "the-code"))
            .collect()
    }

    fn serve(&self, mut stream: TcpStream) {
        let mut reader = BufReader::new(stream.try_clone().unwrap());
        let mut first = String::new();
        if reader.read_line(&mut first).unwrap_or(0) == 0 {
            return;
        }
        let mut headers = String::new();
        let mut length = 0;
        loop {
            let mut line = String::new();
            reader.read_line(&mut line).unwrap();
            if line.trim().is_empty() {
                break;
            }
            if let Some(value) = line.to_lowercase().strip_prefix("content-length: ") {
                length = value.trim().parse().unwrap();
            }
            headers += &line;
        }
        let mut body = vec![0; length];
        reader.read_exact(&mut body).unwrap();
        let mut words = first.split(' ');
        let seen = Seen {
            method: words.next().unwrap().into(),
            path: words.next().unwrap().into(),
            headers,
            body: String::from_utf8(body).unwrap(),
        };
        let (status, body, pause) = {
            let mut state = self.state.lock().unwrap();
            state.seen.push(seen.clone());
            let (status, body) = match state.answers.get(&seen.path) {
                Some(answer) => answer.clone(),
                None => self.route(&mut state, &seen),
            };
            let renewal = seen.body.contains("refresh_token");
            (
                status,
                body,
                if renewal { state.pause } else { Duration::ZERO },
            )
        };
        thread::sleep(pause);
        let body = if body.is_null() {
            String::new()
        } else {
            body.to_string()
        };
        let _ = write!(
            stream,
            "HTTP/1.1 {status} X\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
            body.len()
        );
    }

    fn route(&self, state: &mut State, seen: &Seen) -> (u16, Value) {
        let url = &self.url;
        let error = |status, code: &str| (status, json!({"error": code}));
        match seen.path.as_str() {
            "/.well-known/oauth-authorization-server" => (200, self.metadata()),
            "/.well-known/oauth-protected-resource/api/v1" => (
                200,
                json!({"resource": format!("{url}/api/v1"), "scopes_supported": ["api:read", "api:write"]}),
            ),
            "/oauth/register" => {
                let id = format!("registered-{}", state.clients.len());
                state.clients.push(id.clone());
                (201, json!({"client_id": id}))
            }
            "/oauth/token" => {
                let form = seen.form();
                if !state.clients.contains(&form["client_id"]) {
                    return error(401, "invalid_client");
                }
                if form.get("resource") != Some(&format!("{url}/api/v1")) {
                    return error(400, "invalid_target");
                }
                if form["grant_type"] == "refresh_token" {
                    if form["refresh_token"] != state.refresh {
                        return error(400, "invalid_grant");
                    }
                } else if form["code"] != "the-code"
                    || URL_SAFE_NO_PAD.encode(Sha256::digest(&form["code_verifier"]))
                        != state.challenge
                {
                    return error(400, "invalid_grant");
                }
                state.issued += 1;
                state.refresh = format!("refresh-secret-{}", state.issued);
                (
                    200,
                    json!({
                        "token_type": "bearer", "expires_in": 3600, "scope": "api:read api:write",
                        "access_token": format!("access-secret-{}", state.issued),
                        "refresh_token": state.refresh,
                    }),
                )
            }
            "/oauth/revoke" => (200, Value::Null),
            "/api/v1/accounts" => {
                let rows: Vec<_> = state.accounts.iter().map(|s| json!({"slug": s})).collect();
                (200, json!({"data": rows}))
            }
            "/api/v1/me" if seen.header("x-goodbase-account").is_none() => {
                (400, json!({"errors": {"detail": "account required"}}))
            }
            "/api/v1/me" => (200, me()),
            _ => (200, json!({"data": []})),
        }
    }

    fn metadata(&self) -> Value {
        let url = &self.url;
        json!({
            "issuer": url,
            "authorization_endpoint": format!("{url}/oauth/authorize"),
            "token_endpoint": format!("{url}/oauth/token"),
            "registration_endpoint": format!("{url}/oauth/register"),
            "revocation_endpoint": format!("{url}/oauth/revoke"),
            "code_challenge_methods_supported": ["S256"],
        })
    }
}

fn me() -> Value {
    json!({"data": {
        "principal_kind": "user",
        "user": {"id": "u1", "email": "user@example.com"}, "service_account": null,
        "credential": {"kind": "human_oauth", "id": GRANT, "grant_id": GRANT, "name": "CLI",
            "scopes": ["api:read"], "expires_at": "2026-12-20T04:00:00Z"},
        "account": {"name": "Acme Corp", "slug": "acme"}, "owner": false,
        "permissions": ["members:view"]
    }})
}

fn pairs(text: &str) -> HashMap<String, String> {
    let decode = |text: &str| {
        let mut out = Vec::new();
        let mut bytes = text.bytes();
        while let Some(b) = bytes.next() {
            if b == b'%' {
                let hex = [bytes.next().unwrap(), bytes.next().unwrap()];
                out.push(u8::from_str_radix(std::str::from_utf8(&hex).unwrap(), 16).unwrap());
            } else {
                out.push(b);
            }
        }
        String::from_utf8(out).unwrap()
    };
    text.split('&')
        .filter_map(|pair| pair.split_once('='))
        .map(|(name, value)| (decode(name), decode(value)))
        .collect()
}

struct Waiting {
    child: Child,
    stderr: BufReader<std::process::ChildStderr>,
    shown: String,
    query: HashMap<String, String>,
    port: u16,
}

impl Waiting {
    fn start(home: &TempDir, args: &[&str]) -> Self {
        let mut child = Command::new(stock_binary())
            .args(["login", "--no-browser"])
            .args(args)
            .env("HOME", home.path())
            .env("USERPROFILE", home.path())
            .env("NO_PROXY", "127.0.0.1")
            .env_remove(var("URL"))
            .env_remove(var("API_KEY"))
            .env_remove(var("CLIENT_ID"))
            .env_remove(var("CLIENT_SECRET"))
            .env_remove(var("CLIENT_SCOPES"))
            .env_remove(var("ACCOUNT"))
            .env_remove(var("CONFIG"))
            .env_remove(var("TIMEOUT"))
            .env_remove("XDG_CONFIG_HOME")
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .unwrap();
        let mut stderr = BufReader::new(child.stderr.take().unwrap());
        let mut shown = String::new();
        let url = loop {
            let mut line = String::new();
            assert!(stderr.read_line(&mut line).unwrap() > 0, "{shown}");
            shown += &line;
            if line.contains("/oauth/authorize?") {
                break line.trim().to_owned();
            }
        };
        let query = pairs(url.split_once('?').unwrap().1);
        let port = query["redirect_uri"]
            .strip_prefix("http://127.0.0.1:")
            .and_then(|rest| rest.strip_suffix("/callback"))
            .unwrap()
            .parse()
            .unwrap();
        Self {
            child,
            stderr,
            shown,
            query,
            port,
        }
    }

    fn get(&self, target: &str, host: &str) -> String {
        let mut stream = TcpStream::connect(("127.0.0.1", self.port)).unwrap();
        write!(stream, "GET {target} HTTP/1.1\r\nHost: {host}\r\n\r\n").unwrap();
        let mut text = String::new();
        let _ = stream.read_to_string(&mut text);
        text
    }
    fn callback(&self, query: &str) -> String {
        self.get(
            &format!("/callback?{query}"),
            &format!("127.0.0.1:{}", self.port),
        )
    }
    fn approve(self, fake: &Fake) -> Output {
        fake.with(|s| s.challenge = self.query["code_challenge"].clone());
        let page = self.callback(&format!(
            "code=the-code&state={}&iss={}",
            self.query["state"], fake.url
        ));
        assert!(page.starts_with("HTTP/1.1 200"), "{page}");
        assert!(!page.contains("the-code"));
        self.finish()
    }
    fn finish(mut self) -> Output {
        self.stderr.read_to_string(&mut self.shown).unwrap();
        let mut output = self.child.wait_with_output().unwrap();
        output.stderr = self.shown.into_bytes();
        output
    }
}

fn login(fake: &Fake, home: &TempDir, args: &[&str]) -> Output {
    let out = Waiting::start(home, args).approve(fake);
    assert!(out.status.success(), "{}", err(&out));
    out
}
fn out(output: &Output) -> String {
    String::from_utf8_lossy(&output.stdout).into_owned()
}
fn err(output: &Output) -> String {
    String::from_utf8_lossy(&output.stderr).into_owned()
}
fn file(home: &TempDir) -> Value {
    serde_json::from_slice(&fs::read(home.path().join(config_file())).unwrap()).unwrap()
}
fn write_file(home: &TempDir, config: &Value) {
    fs::write(home.path().join(config_file()), config.to_string()).unwrap();
}
fn unix_now() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_secs()
}

fn signed_in(fake: &Fake, expires_at: u64) -> TempDir {
    let home = TempDir::new().unwrap();
    fake.with(|s| s.refresh = "refresh-secret-old".into());
    write_file(
        &home,
        &json!({"default_env": "dev", "environments": [{
            "name": "dev", "base_url": fake.url, "api_key": "sk_stored",
            "oauth": {
                "base_url": fake.url, "client_id": SHARED,
                "access_token": "access-secret-old", "refresh_token": "refresh-secret-old",
                "expires_at": expires_at, "scopes": ["api:read"], "grant_id": GRANT,
                "account": "acme"
            }
        }]}),
    );
    home
}
fn no_secrets(output: &Output) {
    for text in [out(output), err(output)] {
        assert!(!text.contains("-secret-"), "{text}");
    }
}

#[test]
fn login_uses_pkce_and_stores_a_private_sign_in() {
    let fake = Fake::new();
    let home = TempDir::new().unwrap();
    let waiting = Waiting::start(&home, &["--url", &fake.url]);
    let query = waiting.query.clone();
    assert_eq!(query["response_type"], "code");
    assert_eq!(query["client_id"], SHARED);
    assert_eq!(query["scope"], "api:read api:write");
    assert_eq!(query["code_challenge_method"], "S256");
    assert_eq!(query["resource"], format!("{}/api/v1", fake.url));
    assert_eq!(query["code_challenge"].len(), 43);
    assert!(query["state"].len() >= 43);
    let output = waiting.approve(&fake);
    assert!(output.status.success(), "{}", err(&output));
    no_secrets(&output);
    assert!(out(&output).contains(GRANT) && out(&output).contains("acme"));

    let exchange = &fake.grants("authorization_code")[0];
    assert_eq!(exchange["redirect_uri"], query["redirect_uri"]);
    assert_eq!(exchange["resource"], query["resource"]);
    assert!(exchange["code_verifier"].len() >= 43);
    assert!(fake.seen("/oauth/register").is_empty());
    let accounts = &fake.seen("/api/v1/accounts")[0];
    assert_eq!(accounts.header("x-goodbase-account"), None);

    let env = &file(&home)["environments"][0];
    assert_eq!(env["base_url"], fake.url.as_str());
    let login = &env["oauth"];
    assert_eq!(login["access_token"], "access-secret-1");
    assert_eq!(login["refresh_token"], "refresh-secret-1");
    assert_eq!(login["client_id"], SHARED);
    assert_eq!(login["scopes"], json!(["api:read", "api:write"]));
    assert_eq!(login["grant_id"], GRANT);
    assert!(login["expires_at"].as_u64().unwrap() > unix_now() + 3000);
    #[cfg(unix)]
    for name in [config_file(), format!("{}.lock", config_file())] {
        use std::os::unix::fs::PermissionsExt;
        let mode = fs::metadata(home.path().join(name)).unwrap().permissions();
        assert_eq!(mode.mode() & 0o777, 0o600);
    }

    let output = cli(&home, &["me"], &[], "");
    assert!(output.status.success(), "{}", err(&output));
    let request = fake.seen("/api/v1/me").pop().unwrap();
    assert_eq!(
        request.header("authorization"),
        Some("Bearer access-secret-1")
    );
    assert_eq!(request.header("x-goodbase-account"), Some("acme"));
    assert!(
        cli(&home, &["accounts"], &[("ACCOUNT", "other")], "")
            .status
            .success()
    );
    let request = fake.seen("/api/v1/accounts").pop().unwrap();
    assert_eq!(request.header("x-goodbase-account"), None);
    for (args, vars, account) in [
        (&["files"][..], &[("ACCOUNT", "other")][..], "other"),
        (
            &["files", "--account", "third"],
            &[("ACCOUNT", "other")],
            "third",
        ),
    ] {
        assert!(cli(&home, args, vars, "").status.success());
        let request = fake.seen("/api/v1/files").pop().unwrap();
        assert_eq!(request.header("x-goodbase-account"), Some(account));
    }

    let shown = cli(&home, &["configure", "show"], &[], "");
    no_secrets(&shown);
    assert!(out(&shown).contains(GRANT));
}

#[test]
fn login_registers_a_client_once_when_the_server_has_no_shared_one() {
    let fake = Fake::new();
    fake.with(|s| s.clients.clear());
    let home = TempDir::new().unwrap();
    login(&fake, &home, &["--url", &fake.url]);
    let request: Value = serde_json::from_str(&fake.seen("/oauth/register")[0].body).unwrap();
    assert_eq!(
        request["redirect_uris"],
        json!(["http://127.0.0.1/callback"])
    );
    assert_eq!(request["token_endpoint_auth_method"], "none");
    assert_eq!(
        file(&home)["environments"][0]["oauth"]["client_id"],
        "registered-0"
    );
    login(&fake, &home, &[]);
    assert_eq!(fake.seen("/oauth/register").len(), 1);
}

#[test]
fn requests_that_do_not_answer_this_sign_in_leave_it_waiting() {
    let fake = Fake::new();
    let home = TempDir::new().unwrap();
    let waiting = Waiting::start(&home, &["--url", &fake.url]);
    let (state, issuer) = (waiting.query["state"].clone(), &fake.url);
    let good = format!("code=the-code&state={state}&iss={issuer}");
    // A spare connection, as browsers open them, blocks nothing.
    let idle = TcpStream::connect(("127.0.0.1", waiting.port)).unwrap();
    for query in [
        format!("code=evil&state=guess&iss={issuer}"),
        format!("code=evil&iss={issuer}"),
        format!("error=access_denied&state=guess&iss={issuer}"),
        format!("code=evil&{good}"),
    ] {
        let page = waiting.callback(&query);
        assert!(page.starts_with("HTTP/1.1 404"), "{query}: {page}");
    }
    let host = format!("127.0.0.1:{}", waiting.port);
    assert!(
        waiting
            .get(&format!("/other?{good}"), &host)
            .starts_with("HTTP/1.1 404")
    );
    // A name that was made to resolve to this computer.
    assert!(
        waiting
            .get(&format!("/callback?{good}"), "evil.example")
            .starts_with("HTTP/1.1 404")
    );
    assert!(waiting.approve(&fake).status.success());
    drop(idle);
    assert_eq!(fake.grants("authorization_code").len(), 1);
}

#[test]
fn a_denied_foreign_or_missing_answer_stores_nothing() {
    let fake = Fake::new();
    for (query, reason) in [
        (
            "error=access_denied&state={state}&iss={issuer}",
            "access was denied",
        ),
        (
            "code=the-code&state={state}&iss=http://elsewhere.example",
            "another server",
        ),
        ("code=the-code&state={state}", "another server"),
    ] {
        let home = TempDir::new().unwrap();
        let waiting = Waiting::start(&home, &["--url", &fake.url]);
        let query = query
            .replace("{state}", &waiting.query["state"])
            .replace("{issuer}", &fake.url);
        waiting.callback(&query);
        let output = waiting.finish();
        assert_eq!(output.status.code(), Some(1));
        assert!(err(&output).contains(reason), "{}", err(&output));
        assert!(!home.path().join(config_file()).exists());
    }
    let home = TempDir::new().unwrap();
    let output = Waiting::start(&home, &["--url", &fake.url, "--wait", "1"]).finish();
    assert_eq!(output.status.code(), Some(1));
    assert!(err(&output).contains("no sign-in arrived within 1 seconds"));
    assert!(!home.path().join(config_file()).exists());
    assert!(fake.grants("authorization_code").is_empty());
}

#[test]
fn login_refuses_unsuitable_servers_before_opening_a_page() {
    let attempt = |url: &str, extra: &[&str]| {
        let home = TempDir::new().unwrap();
        let mut args = vec!["login", "--no-browser", "--wait=1", "--url", url];
        args.extend(extra);
        let output = cli(&home, &args, &[], "");
        assert_eq!(output.status.code(), Some(1), "{url}");
        assert!(!err(&output).contains("/oauth/authorize?"));
        assert!(!home.path().join(config_file()).exists());
        err(&output)
    };
    for url in [
        "http://app.example.com",
        "http://127.0.0.1.example.com",
        "https://user@app.example.com",
        "ftp://localhost",
    ] {
        assert!(attempt(url, &[]).contains("signing in needs https"));
    }
    let metadata = "/.well-known/oauth-authorization-server";
    for (field, value, reason) in [
        (
            "issuer",
            json!("https://elsewhere.example"),
            "elsewhere.example",
        ),
        (
            "token_endpoint",
            json!("https://elsewhere.example/oauth/token"),
            "token_endpoint is missing or elsewhere",
        ),
        (
            "revocation_endpoint",
            Value::Null,
            "revocation_endpoint is missing or elsewhere",
        ),
        ("code_challenge_methods_supported", json!(["plain"]), "S256"),
    ] {
        let fake = Fake::new();
        let mut data = fake.metadata();
        data[field] = value;
        fake.answer(metadata, 200, data);
        let error = attempt(&fake.url, &[]);
        assert!(error.contains(reason), "{field}: {error}");
        assert!(fake.seen("/oauth/token").is_empty());
    }
    let fake = Fake::new();
    // A neighbouring port starts with the same characters.
    let mut data = fake.metadata();
    data["token_endpoint"] = json!(format!("{}0/oauth/token", fake.url));
    fake.answer(metadata, 200, data);
    assert!(attempt(&fake.url, &[]).contains("token_endpoint"));

    let fake = Fake::new();
    assert!(attempt(&fake.url, &["--scopes", "api:raed"]).contains("no scope api:raed"));
    fake.answer(metadata, 404, json!({}));
    let refused = attempt(&fake.url, &[]);
    assert!(refused.contains("does not offer sign-in"), "{refused}");
    assert!(
        refused.contains(&format!("--url {} --api-key <key>", fake.url)),
        "{refused}"
    );
}

#[test]
fn login_checks_the_account_and_revokes_what_it_does_not_keep() {
    let fake = Fake::new();
    fake.with(|s| s.accounts = vec!["acme", "beta"]);
    let home = TempDir::new().unwrap();
    let args = ["--url", &fake.url, "--account", "nope"];
    let output = Waiting::start(&home, &args).approve(&fake);
    assert_eq!(output.status.code(), Some(1));
    assert!(err(&output).contains("Your accounts: acme, beta"));
    no_secrets(&output);
    assert!(!home.path().join(config_file()).exists());
    assert_eq!(
        fake.seen("/oauth/revoke")[0].form()["token"],
        "refresh-secret-1"
    );

    let output = login(&fake, &home, &["--url", &fake.url]);
    assert!(out(&output).contains("No account is selected"));
    login(&fake, &home, &["--account", "beta"]);
    assert_eq!(file(&home)["environments"][0]["oauth"]["account"], "beta");
    let revoked: Vec<_> = fake
        .seen("/oauth/revoke")
        .iter()
        .map(|s| s.form()["token"].clone())
        .collect();
    assert!(revoked.contains(&"refresh-secret-2".into()), "{revoked:?}");
    assert!(!revoked.contains(&"refresh-secret-3".into()));
    login(&fake, &home, &[]);
    assert_eq!(file(&home)["environments"][0]["oauth"]["account"], "beta");
}

#[test]
fn an_expired_token_is_renewed_and_saved_before_the_request() {
    let fake = Fake::new();
    let home = signed_in(&fake, unix_now() - 10);
    let output = cli(&home, &["me"], &[], "");
    assert!(output.status.success(), "{}", err(&output));
    let renewal = &fake.grants("refresh_token")[0];
    assert_eq!(renewal["refresh_token"], "refresh-secret-old");
    assert_eq!(renewal["client_id"], SHARED);
    assert_eq!(renewal["resource"], format!("{}/api/v1", fake.url));
    assert_eq!(
        fake.seen("/api/v1/me")[0].header("authorization"),
        Some("Bearer access-secret-1")
    );
    let env = &file(&home)["environments"][0];
    assert_eq!(env["oauth"]["refresh_token"], "refresh-secret-1");
    assert_eq!(env["oauth"]["grant_id"], GRANT);
    assert_eq!(env["api_key"], "sk_stored");
    assert!(cli(&home, &["me"], &[], "").status.success());
    assert_eq!(fake.grants("refresh_token").len(), 1);
}

#[test]
fn commands_running_at_once_renew_the_token_once() {
    let fake = Fake::new();
    fake.with(|s| s.pause = Duration::from_millis(300));
    let home = signed_in(&fake, 0);
    let outputs: Vec<Output> = thread::scope(|scope| {
        let runs: Vec<_> = (0..6)
            .map(|_| scope.spawn(|| cli(&home, &["me"], &[], "")))
            .collect();
        runs.into_iter().map(|run| run.join().unwrap()).collect()
    });
    for output in outputs {
        assert!(output.status.success(), "{}", err(&output));
    }
    assert_eq!(fake.grants("refresh_token").len(), 1);
    assert_eq!(
        file(&home)["environments"][0]["oauth"]["refresh_token"],
        "refresh-secret-1"
    );
}

#[test]
fn configure_during_a_renewal_does_not_bring_the_old_token_back() {
    let fake = Fake::new();
    fake.with(|s| s.pause = Duration::from_millis(500));
    let home = signed_in(&fake, 0);
    thread::scope(|scope| {
        let request = scope.spawn(|| cli(&home, &["me"], &[], ""));
        while fake.grants("refresh_token").is_empty() {
            thread::sleep(Duration::from_millis(5));
        }
        let args = ["configure", "--env", "other", "--api-key", "sk_other"];
        assert!(cli(&home, &args, &[], "").status.success());
        assert!(request.join().unwrap().status.success());
    });
    let data = file(&home);
    assert_eq!(
        data["environments"][0]["oauth"]["refresh_token"],
        "refresh-secret-1"
    );
    assert_eq!(data["environments"][1]["api_key"], "sk_other");
}

#[test]
fn a_refused_renewal_asks_for_a_new_sign_in_without_showing_tokens() {
    let fake = Fake::new();
    let home = signed_in(&fake, 0);
    fake.with(|s| s.refresh = "refresh-secret-rotated-elsewhere".into());
    let output = cli(&home, &["me"], &[], "");
    assert_eq!(output.status.code(), Some(1));
    assert!(err(&output).contains("expired or was revoked"));
    assert!(err(&output).contains("login' to sign in again"));
    no_secrets(&output);
    assert!(fake.seen("/api/v1/me").is_empty());

    // A server that echoes what it was sent does not get it printed either.
    let echo = json!({"error": "refresh-secret-old", "error_description": "refresh-secret-old"});
    fake.answer("/oauth/token", 500, echo);
    let output = cli(&home, &["me"], &[], "");
    assert!(err(&output).contains("500"), "{}", err(&output));
    no_secrets(&output);
    assert_eq!(
        file(&home)["environments"][0]["oauth"]["refresh_token"],
        "refresh-secret-old"
    );
}

#[test]
fn a_sign_in_is_never_sent_to_another_server() {
    let (fake, other) = (Fake::new(), Fake::new());
    for expires_at in [0, unix_now() + 3600] {
        let home = signed_in(&fake, expires_at);
        let vars = [("URL", other.url.as_str())];
        let output = cli(&home, &["me"], &vars, "");
        assert_eq!(output.status.code(), Some(1));
        assert!(err(&output).contains("belongs to"), "{}", err(&output));
        no_secrets(&output);
        // Public endpoints need no credential, and get none.
        assert!(cli(&home, &["openapi"], &vars, "").status.success());

        let args = ["configure", "--env=dev", "--url", other.url.as_str()];
        let output = cli(&home, &args, &[], "");
        assert!(out(&output).contains("belongs to"), "{}", out(&output));
        assert_eq!(cli(&home, &["me"], &[], "").status.code(), Some(1));
        // Signing out still goes to the server the tokens came from.
        assert!(cli(&home, &["logout"], &[], "").status.success());
    }
    assert!(!fake.seen("/oauth/revoke").is_empty());
    let seen = other.state.lock().unwrap().seen.clone();
    assert!(!seen.is_empty());
    assert!(seen.iter().all(|s| s.path == "/api/v1/openapi"), "{seen:?}");
    assert!(!format!("{seen:?}").contains("-secret-"));
}

#[test]
fn a_key_variable_wins_over_the_sign_in() {
    let fake = Fake::new();
    let home = signed_in(&fake, 0);
    let vars = [("API_KEY", "sk_sa_fixture")];
    cli(&home, &["files"], &vars, "");
    let request = &fake.seen("/api/v1/files")[0];
    assert_eq!(
        request.header("authorization"),
        Some("Bearer sk_sa_fixture")
    );
    assert_eq!(request.header("x-goodbase-account"), None);
    assert!(fake.grants("refresh_token").is_empty());
}

#[test]
fn logout_revokes_both_tokens_and_keeps_the_rest() {
    let fake = Fake::new();
    let home = signed_in(&fake, unix_now() + 3600);
    let output = cli(&home, &["logout"], &[], "");
    assert!(output.status.success(), "{}", err(&output));
    no_secrets(&output);
    let revoked: Vec<_> = fake
        .seen("/oauth/revoke")
        .iter()
        .map(|s| {
            assert_eq!(s.method, "POST");
            let form = s.form();
            assert_eq!(form["client_id"], SHARED);
            form["token"].clone()
        })
        .collect();
    assert_eq!(revoked, ["refresh-secret-old", "access-secret-old"]);
    let env = &file(&home)["environments"][0];
    assert!(env.get("oauth").is_none());
    assert_eq!(env["api_key"], "sk_stored");
    let output = cli(&home, &["logout"], &[], "");
    assert!(output.status.success());
    assert!(out(&output).contains("not signed in"));
    assert_eq!(fake.seen("/oauth/revoke").len(), 2);
}

#[test]
fn logout_removes_the_tokens_even_when_the_server_cannot_revoke_them() {
    let fake = Fake::new();
    let home = signed_in(&fake, unix_now() + 3600);
    fake.answer("/oauth/revoke", 503, json!({}));
    let output = cli(&home, &["logout"], &[], "");
    assert_eq!(output.status.code(), Some(1));
    assert!(err(&output).contains("may still accept them"));
    no_secrets(&output);
    assert!(file(&home)["environments"][0].get("oauth").is_none());
}

#[test]
fn a_rejected_sign_in_says_what_to_do() {
    let fake = Fake::new();
    let home = signed_in(&fake, unix_now() + 3600);
    fake.answer(
        "/api/v1/me",
        401,
        json!({"errors": {"detail": "no access-secret-old here"}}),
    );
    let output = cli(&home, &["me"], &[], "");
    assert!(err(&output).starts_with("Error: 401 "));
    assert!(err(&output).contains("login' to sign in again"));
    no_secrets(&output);
}

#[test]
fn the_callback_listens_on_loopback_only() {
    let fake = Fake::new();
    let home = TempDir::new().unwrap();
    let mut waiting = Waiting::start(&home, &["--url", &fake.url]);
    // Any other address of this computer must refuse the connection.
    let address: SocketAddr = ([127, 0, 0, 2], waiting.port).into();
    if cfg!(target_os = "linux") {
        assert!(TcpStream::connect_timeout(&address, Duration::from_secs(1)).is_err());
    }
    waiting.child.kill().unwrap();
}

#[test]
fn custom_headers_for_a_request_body_stay_out_of_a_renewal() {
    let fake = Fake::new();
    let home = signed_in(&fake, 0);
    let args = [
        "api",
        "POST",
        "/widgets",
        "--body={}",
        "--header=Content-Type: application/vnd.api+json",
        "--header=Content-Encoding: gzip",
        "--header=Idempotency-Key: once",
        "--header=X-Trace: t1",
    ];
    let output = cli(&home, &args, &[], "");
    assert!(output.status.success(), "{}", err(&output));
    let renewal = &fake.seen("/oauth/token")[0];
    let types: Vec<_> = renewal
        .headers
        .lines()
        .filter(|line| line.to_lowercase().starts_with("content-type:"))
        .collect();
    assert_eq!(types.len(), 1, "{types:?}");
    assert_eq!(
        renewal.header("content-type"),
        Some("application/x-www-form-urlencoded")
    );
    assert_eq!(renewal.header("content-encoding"), None);
    assert_eq!(renewal.header("idempotency-key"), None);
    assert_eq!(renewal.header("x-trace"), Some("t1"));
    let request = &fake.seen("/api/v1/widgets")[0];
    assert_eq!(request.header("idempotency-key"), Some("once"));
    assert_eq!(request.header("content-encoding"), Some("gzip"));
}

#[cfg(unix)]
#[test]
fn a_renewed_token_that_cannot_be_saved_still_serves_the_request() {
    use std::os::unix::fs::PermissionsExt;
    let fake = Fake::new();
    fake.with(|s| s.pause = Duration::from_millis(500));
    let home = signed_in(&fake, 0);
    let mode = |mode| fs::set_permissions(home.path(), fs::Permissions::from_mode(mode)).unwrap();
    let output = thread::scope(|scope| {
        let request = scope.spawn(|| cli(&home, &["me"], &[], ""));
        while fake.grants("refresh_token").is_empty() {
            thread::sleep(Duration::from_millis(5));
        }
        mode(0o500);
        request.join().unwrap()
    });
    mode(0o700);
    assert!(output.status.success(), "{}", err(&output));
    assert_eq!(
        fake.seen("/api/v1/me")[0].header("authorization"),
        Some("Bearer access-secret-1")
    );
    assert!(
        err(&output).contains("could not be saved") && err(&output).contains("login"),
        "{}",
        err(&output)
    );
    no_secrets(&output);
}

#[test]
fn a_stored_key_is_never_sent_to_another_server() {
    let (old, new) = (Fake::new(), Fake::new());
    let configured = || {
        let home = TempDir::new().unwrap();
        let args = ["configure", "--url", &old.url, "--api-key", "sk_sa_old"];
        assert!(cli(&home, &args, &[], "").status.success());
        home
    };
    let key = |home: &TempDir| file(home)["environments"][0]["api_key"].clone();

    // The same address written differently keeps the key.
    let home = configured();
    let same = format!("{}/", old.url);
    assert!(
        cli(&home, &["configure", "--url", &same], &[], "")
            .status
            .success()
    );
    assert_eq!(key(&home), "sk_sa_old");
    assert!(cli(&home, &["files"], &[], "").status.success());

    let output = cli(&home, &["configure", "--url", &new.url], &[], "");
    assert!(
        out(&output).contains("API key") && out(&output).contains(&old.url),
        "{}",
        out(&output)
    );
    assert!(key(&home).is_null());
    assert_eq!(cli(&home, &["files"], &[], "").status.code(), Some(1));

    let home = configured();
    let output = login(&new, &home, &["--url", &new.url]);
    assert!(
        err(&output).contains("API key") && err(&output).contains(&old.url),
        "{}",
        err(&output)
    );
    assert!(key(&home).is_null());
    assert!(cli(&home, &["logout"], &[], "").status.success());
    assert_eq!(cli(&home, &["files"], &[], "").status.code(), Some(1));

    // A prompt answered with another address, and no key.
    let home = configured();
    let answers = format!("{}\n\n", new.url);
    assert!(cli(&home, &["configure"], &[], &answers).status.success());
    assert!(key(&home).is_null());

    // A URL variable does not change the file, but takes no key from it.
    let home = configured();
    let vars = [("URL", new.url.as_str())];
    let output = cli(&home, &["files"], &vars, "");
    assert_eq!(output.status.code(), Some(1));
    assert!(err(&output).contains(&old.url), "{}", err(&output));
    assert!(!err(&output).contains("sk_sa_old"));
    assert!(cli(&home, &["openapi"], &vars, "").status.success());
    assert_eq!(key(&home), "sk_sa_old");
    let vars = [("URL", old.url.as_str())];
    assert!(cli(&home, &["files"], &vars, "").status.success());

    let seen = format!("{:?}", new.state.lock().unwrap().seen);
    assert!(!seen.contains("sk_sa_old"), "{seen}");
    assert!(new.seen("/api/v1/files").is_empty());
}

#[test]
fn logout_tries_both_tokens_when_the_first_revocation_fails() {
    let fake = Fake::new();
    let home = signed_in(&fake, unix_now() + 3600);
    fake.answer("/oauth/revoke", 503, json!({}));
    let output = cli(&home, &["logout"], &[], "");
    assert_eq!(output.status.code(), Some(1));
    assert!(err(&output).contains("503"), "{}", err(&output));
    assert_eq!(fake.seen("/oauth/revoke").len(), 2);
}

#[test]
fn configure_with_a_key_for_a_new_server_says_how_to_use_it() {
    let (old, new) = (Fake::new(), Fake::new());
    let home = signed_in(&old, unix_now() + 3600);
    let args = [
        "configure",
        "--env=dev",
        "--url",
        &new.url,
        "--api-key=sk_sa_new",
    ];
    let output = cli(&home, &args, &[], "");
    assert!(out(&output).contains("logout' to use the API key"));
    assert!(cli(&home, &["logout"], &[], "").status.success());
    assert!(cli(&home, &["files"], &[], "").status.success());
    assert_eq!(
        new.seen("/api/v1/files")[0].header("authorization"),
        Some("Bearer sk_sa_new")
    );
}

#[test]
fn a_registered_client_is_kept_after_logout() {
    let fake = Fake::new();
    fake.with(|s| s.clients.clear());
    let home = TempDir::new().unwrap();
    for _ in 0..3 {
        login(&fake, &home, &["--url", &fake.url]);
        assert!(cli(&home, &["logout"], &[], "").status.success());
    }
    assert_eq!(fake.seen("/oauth/register").len(), 1);
    let other = Fake::new();
    other.with(|s| s.clients = vec!["someone-else".into()]);
    login(&other, &home, &["--url", &other.url]);
    assert_eq!(other.seen("/oauth/register").len(), 1);
    assert!(!format!("{:?}", other.seen("/oauth/token")).contains("registered-0"));
}
