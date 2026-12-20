//! Acting as a service account with an OAuth client, against a server that
//! behaves like the app's: exact issuer and resource, and no refresh token.

mod common;

use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
use common::{config_file, stock_cli as cli};
use goodbase_cli::{
    args::Args,
    client::{Client, block_on},
};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::{
    collections::HashMap,
    fs,
    io::{BufRead, BufReader, Read, Write},
    net::{TcpListener, TcpStream},
    path::PathBuf,
    process::Output,
    sync::{Arc, Mutex},
    thread,
    time::Duration,
};
use tempfile::TempDir;

const ID: &str = "0193a000-0000-7000-8000-00000000000a";
const OTHER_ID: &str = "0193a000-0000-7000-8000-00000000000b";
const SECRET: &str = "gbsa_sec_do-not-show-this-secret";

#[derive(Clone, Debug)]
struct Seen {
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
        let decode = |text: &str| {
            text.replace("%20", " ")
                .replace("%3A", ":")
                .replace("%2F", "/")
        };
        self.body
            .split('&')
            .filter_map(|pair| pair.split_once('='))
            .map(|(name, value)| (decode(name), decode(value)))
            .collect()
    }
}

struct State {
    seen: Vec<Seen>,
    answers: HashMap<String, (u16, Value)>,
    accepted_tokens: Vec<String>,
    issued: usize,
    secret: &'static str,
    lifetime: u64,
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
                accepted_tokens: Vec::new(),
                issued: 0,
                secret: SECRET,
                lifetime: 900,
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
    fn revoke_tokens(&self) {
        self.with(|s| s.accepted_tokens.clear());
    }
    fn all(&self) -> Vec<Seen> {
        self.state.lock().unwrap().seen.clone()
    }
    fn seen(&self, path: &str) -> Vec<Seen> {
        self.all().into_iter().filter(|s| s.path == path).collect()
    }
    fn token_requests(&self) -> usize {
        self.seen("/oauth/token").len()
    }
    fn bearers(&self, path: &str) -> Vec<String> {
        self.seen(path)
            .iter()
            .map(|s| s.header("authorization").unwrap_or("none").to_owned())
            .collect()
    }

    fn serve(&self, mut stream: TcpStream) {
        let mut reader = BufReader::new(stream.try_clone().unwrap());
        let mut first = String::new();
        if reader.read_line(&mut first).unwrap_or(0) == 0 {
            return;
        }
        let (mut headers, mut length) = (String::new(), 0);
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
        let seen = Seen {
            path: first.split(' ').nth(1).unwrap().into(),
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
            let token = seen.path == "/oauth/token";
            (
                status,
                body,
                if token { state.pause } else { Duration::ZERO },
            )
        };
        thread::sleep(pause);
        let body = body.to_string();
        let _ = write!(
            stream,
            "HTTP/1.1 {status} X\r\nLocation: http://127.0.0.1:1/\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
            body.len()
        );
    }

    fn route(&self, state: &mut State, seen: &Seen) -> (u16, Value) {
        let url = &self.url;
        match seen.path.as_str() {
            "/.well-known/oauth-authorization-server" => (200, self.metadata()),
            "/oauth/token" => {
                let form = seen.form();
                if form["client_secret"] != state.secret {
                    return (401, json!({"error": "invalid_client"}));
                }
                if form.get("resource") != Some(&format!("{url}/api/v1")) {
                    return (400, json!({"error": "invalid_target"}));
                }
                state.issued += 1;
                let token = format!("service-token-{}", state.issued);
                state.accepted_tokens.push(token.clone());
                (
                    200,
                    json!({
                        "token_type": "bearer", "access_token": token,
                        "expires_in": state.lifetime, "scope": form["scope"],
                    }),
                )
            }
            "/api/v1/openapi" => (200, json!({})),
            _ => {
                let known = seen
                    .header("authorization")
                    .and_then(|value| value.strip_prefix("Bearer "))
                    .is_some_and(|t| {
                        t.starts_with("sk_") || state.accepted_tokens.iter().any(|v| v == t)
                    });
                if known {
                    (200, json!({"data": []}))
                } else {
                    (401, json!({"errors": {"detail": "Unauthorized"}}))
                }
            }
        }
    }

    fn metadata(&self) -> Value {
        let url = &self.url;
        json!({
            "issuer": url,
            "authorization_endpoint": format!("{url}/oauth/authorize"),
            "token_endpoint": format!("{url}/oauth/token"),
            "revocation_endpoint": format!("{url}/oauth/revoke"),
            "code_challenge_methods_supported": ["S256"],
        })
    }
}

fn vars(url: &str) -> [(&str, &str); 3] {
    [("URL", url), ("CLIENT_ID", ID), ("CLIENT_SECRET", SECRET)]
}
fn cache(home: &TempDir) -> PathBuf {
    home.path().join(format!("{}.tokens", config_file()))
}
fn err(output: &Output) -> String {
    String::from_utf8_lossy(&output.stderr).into_owned()
}
fn ok(output: &Output) {
    assert!(output.status.success(), "{}", err(output));
    no_secret(output);
}
fn failed(output: &Output, reason: &str) {
    assert_eq!(output.status.code(), Some(1));
    assert!(err(output).contains(reason), "{reason}: {}", err(output));
    no_secret(output);
}
fn no_secret(output: &Output) {
    for bytes in [&output.stdout, &output.stderr] {
        let text = String::from_utf8_lossy(bytes);
        assert!(
            !text.contains(SECRET) && !text.contains("service-token-"),
            "{text}"
        );
    }
}

#[test]
fn variables_alone_get_a_token_that_later_commands_reuse() {
    let fake = Fake::new();
    let home = TempDir::new().unwrap();
    let mut all = vars(&fake.url).to_vec();
    all.push(("ACCOUNT", "ignored"));
    for _ in 0..2 {
        ok(&cli(&home, &["files"], &all, ""));
    }
    assert_eq!(fake.token_requests(), 1);
    let request = &fake.seen("/oauth/token")[0];
    assert_eq!(request.header("authorization"), None);
    let form = request.form();
    assert_eq!(form["grant_type"], "client_credentials");
    assert_eq!(form["client_id"], ID);
    assert_eq!(form["client_secret"], SECRET);
    assert_eq!(form["scope"], "api:read api:write");
    assert_eq!(form["resource"], format!("{}/api/v1", fake.url));
    for request in fake.seen("/api/v1/files") {
        assert_eq!(
            request.header("authorization"),
            Some("Bearer service-token-1")
        );
        assert_eq!(request.header("x-goodbase-account"), None);
    }

    let mut names = Vec::new();
    for entry in fs::read_dir(home.path()).unwrap() {
        let path = entry.unwrap().path();
        assert!(!fs::read_to_string(&path).unwrap().contains(SECRET));
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mode = fs::metadata(&path).unwrap().permissions().mode();
            assert_eq!(mode & 0o777, 0o600, "{path:?}");
        }
        names.push(path);
    }
    assert!(names.contains(&cache(&home)), "{names:?}");
}

#[test]
fn a_token_about_to_expire_is_not_used_again() {
    let fake = Fake::new();
    fake.with(|s| s.lifetime = 20);
    let home = TempDir::new().unwrap();
    for _ in 0..2 {
        ok(&cli(&home, &["files"], &vars(&fake.url), ""));
    }
    assert_eq!(
        fake.bearers("/api/v1/files"),
        ["Bearer service-token-1", "Bearer service-token-2"]
    );
}

#[test]
fn a_refused_cached_token_is_replaced_once() {
    let fake = Fake::new();
    let home = TempDir::new().unwrap();
    let post = ["api", "POST", "/widgets", "--body", r#"{"name":"x"}"#];
    ok(&cli(&home, &["files"], &vars(&fake.url), ""));
    fake.revoke_tokens();
    ok(&cli(&home, &post, &vars(&fake.url), ""));
    let sent = fake.seen("/api/v1/widgets");
    assert_eq!(
        fake.bearers("/api/v1/widgets"),
        ["Bearer service-token-1", "Bearer service-token-2"]
    );
    assert!(sent.iter().all(|s| s.body == r#"{"name":"x"}"#));
    ok(&cli(&home, &["files"], &vars(&fake.url), ""));
    assert_eq!(fake.token_requests(), 2);

    fake.answer("/api/v1/me", 401, json!({"errors": {"detail": SECRET}}));
    failed(&cli(&home, &["me"], &vars(&fake.url), ""), "401");
    assert_eq!(fake.seen("/api/v1/me").len(), 2);
    assert_eq!(fake.token_requests(), 3);
    // A token that was just issued is not worth replacing.
    let fresh = TempDir::new().unwrap();
    failed(&cli(&fresh, &["me"], &vars(&fake.url), ""), "401");
    assert_eq!(fake.seen("/api/v1/me").len(), 3);
    assert_eq!(fake.token_requests(), 4);

    fake.revoke_tokens();
    fake.answer("/oauth/token", 401, json!({"error": "invalid_client"}));
    let output = cli(&home, &["files"], &vars(&fake.url), "");
    failed(&output, "refused the OAuth client");
}

#[test]
fn options_win_over_variables_and_those_over_what_is_stored() {
    let fake = Fake::new();
    let home = TempDir::new().unwrap();
    let config = json!({"default_env": "dev", "default_account": "acme", "environments": [{
        "name": "dev", "base_url": fake.url, "api_key": "sk_stored",
        "oauth": {
            "base_url": fake.url, "client_id": "c", "access_token": "person",
            "refresh_token": null, "expires_at": u64::MAX, "scopes": [], "grant_id": null,
            "account": "acme"
        }
    }]});
    fs::write(home.path().join(config_file()), config.to_string()).unwrap();
    let last = |args: &[&str], vars: &[(&str, &str)]| {
        ok(&cli(&home, args, vars, ""));
        fake.bearers("/api/v1/files").pop().unwrap()
    };
    let (id, secret) = (("CLIENT_ID", ID), ("CLIENT_SECRET", SECRET));
    let key = ("API_KEY", "sk_sa_variable");
    let options = ["files", "--client-id", ID, "--client-secret", SECRET];

    assert_eq!(last(&["files"], &[id, secret]), "Bearer service-token-1");
    assert_eq!(
        last(&["files"], &[id, secret, key]),
        "Bearer sk_sa_variable"
    );
    assert_eq!(last(&["files"], &[id, key]), "Bearer sk_sa_variable");
    assert_eq!(last(&options, &[key]), "Bearer service-token-1");
    // The secret can stay out of the process list.
    assert_eq!(
        last(&options[..3], &[key, secret]),
        "Bearer service-token-1"
    );
    assert_eq!(fake.token_requests(), 1);
    assert!(
        fake.seen("/api/v1/files")
            .iter()
            .all(|s| s.header("x-goodbase-account").is_none())
    );
    let stored = fs::read_to_string(home.path().join(config_file())).unwrap();
    assert_eq!(stored, config.to_string());
}

#[test]
fn half_a_client_and_contradictions_are_refused_before_any_request() {
    let fake = Fake::new();
    let home = TempDir::new().unwrap();
    let url = ("URL", fake.url.as_str());
    let (id, secret) = (("CLIENT_ID", ID), ("CLIENT_SECRET", SECRET));
    let key = ("API_KEY", "sk_sa_variable");
    let client = ["--client-id", ID, "--client-secret", SECRET];
    for (args, vars, reason) in [
        (&["files"][..], &[url, id][..], "needs its secret"),
        (&["files"], &[url, secret], "needs its ID"),
        (
            &["files", "--client-id", ID],
            &[url, key],
            "needs its secret",
        ),
        (
            &["files", "--client-secret", SECRET],
            &[url, key],
            "needs its ID",
        ),
        (
            &["files", "--client-id=", "--client-secret", SECRET],
            &[url, id],
            "--client-id requires a value",
        ),
        (
            &["files", "--account", "acme"],
            &[url, id, secret],
            "Omit --account",
        ),
        (
            &["api", "GET", "/files", "--account", "acme"],
            &[url, id, secret],
            "Omit --account",
        ),
        (
            &["files", "--client-scopes", "api:read"],
            &[url],
            "needs its ID",
        ),
        (
            &["files", "--client-scopes", "api:read"],
            &[url, key, id, secret],
            "API_KEY is used",
        ),
        (
            &["files", "--client-scopes", ","],
            &[url, id, secret],
            "at least one scope",
        ),
    ] {
        failed(&cli(&home, args, vars, ""), reason);
    }
    for command in ["configure", "login", "logout", "openapi"] {
        let args: Vec<_> = [command].into_iter().chain(client).collect();
        failed(
            &cli(&home, &args, &[url], ""),
            "Unknown option: --client-id",
        );
    }
    assert!(fake.all().is_empty(), "{:?}", fake.all());
    // Public endpoints need no token, so half a client is no problem either.
    for vars in [&[url, id, secret][..], &[url, id], &[url, secret]] {
        ok(&cli(&home, &["openapi"], vars, ""));
    }
    assert_eq!(fake.token_requests(), 0);
}

#[test]
fn a_cached_token_belongs_to_one_server_client_and_scope_set() {
    let (fake, other) = (Fake::new(), Fake::new());
    let home = TempDir::new().unwrap();
    let run = |url: &str, extra: &[&str]| {
        let args: Vec<_> = ["files"].into_iter().chain(extra.iter().copied()).collect();
        ok(&cli(&home, &args, &vars(url), ""));
    };
    run(&fake.url, &[]);
    run(&other.url, &[]);
    // One request each: neither server was ever shown the other's token.
    assert_eq!(fake.bearers("/api/v1/files").len(), 1);
    assert_eq!(other.bearers("/api/v1/files").len(), 1);
    assert_eq!((fake.token_requests(), other.token_requests()), (1, 1));
    run(&fake.url, &["--client-id", OTHER_ID]);
    run(&fake.url, &["--client-scopes", "api:read"]);
    assert_eq!(fake.seen("/oauth/token")[2].form()["scope"], "api:read");
    run(&fake.url, &["--client-scopes", "api:write\n\tapi:read"]);
    run(&fake.url, &["--client-scopes", "api:write,api:read"]);
    run(&format!("{}/", fake.url), &[]);
    run(&fake.url, &["--client-id", OTHER_ID]);
    assert_eq!(fake.token_requests(), 3);
    run(&other.url, &[]);
    assert_eq!(other.token_requests(), 1);
}

#[test]
fn the_secret_goes_only_to_a_safe_endpoint_of_the_server() {
    let issuer = Fake::new();
    let home = TempDir::new().unwrap();
    ok(&cli(&home, &["files"], &vars(&issuer.url), ""));
    let intact = fs::read_to_string(cache(&home)).unwrap();
    for url in ["http://app.example.com", "https://user@app.example.com"] {
        // Not even a token that is in the file.
        let moved = intact.replace(&issuer.url, url);
        assert_ne!(moved, intact);
        fs::write(cache(&home), moved).unwrap();
        let output = cli(&home, &["files"], &vars(url), "");
        failed(&output, "signing in needs https");
    }
    let fake = Fake::new();
    let metadata = "/.well-known/oauth-authorization-server";
    for (field, value) in [
        ("token_endpoint", json!("https://elsewhere.example/token")),
        (
            "token_endpoint",
            json!(format!("{}0/oauth/token", fake.url)),
        ),
        ("issuer", json!("https://elsewhere.example")),
    ] {
        let mut data = fake.metadata();
        data[field] = value;
        fake.answer(metadata, 200, data);
        failed(&cli(&home, &["files"], &vars(&fake.url), ""), "elsewhere");
    }
    fake.answer(metadata, 302, json!({}));
    failed(&cli(&home, &["files"], &vars(&fake.url), ""), "redirect");
    assert_eq!(fake.token_requests(), 0);

    fake.answer(metadata, 200, fake.metadata());
    fake.answer("/oauth/token", 307, json!({}));
    failed(&cli(&home, &["files"], &vars(&fake.url), ""), "redirect");
    assert!(fake.seen("/api/v1/files").is_empty());
}

#[test]
fn refusals_say_what_to_do_and_never_repeat_the_secret() {
    let fake = Fake::new();
    let home = TempDir::new().unwrap();
    let secret = "gbsa_sec_lowercase";
    for (status, error, reason) in [
        (401, "invalid_client", "Check its ID and secret"),
        (400, "invalid_scope", "--client-scopes"),
        (429, "rate_limited", "Try again later"),
        (
            503,
            "temporarily_unavailable",
            "503 temporarily_unavailable",
        ),
        (500, secret, "500"),
    ] {
        let body = json!({"error": error, "error_description": secret});
        fake.answer("/oauth/token", status, body);
        let mut vars = vars(&fake.url);
        vars[2].1 = if error == secret {
            // An error code has no digits or dashes, and neither has this.
            secret
        } else {
            SECRET
        };
        let output = cli(&home, &["files"], &vars, "");
        failed(&output, reason);
        assert!(!err(&output).contains(secret), "{}", err(&output));
    }
    fake.answer(
        "/oauth/token",
        200,
        json!({"access_token": "service-token-x"}),
    );
    failed(&cli(&home, &["files"], &vars(&fake.url), ""), "not valid");
    assert!(fake.seen("/api/v1/files").is_empty());
    assert!(!cache(&home).exists());
}

#[test]
fn a_damaged_cache_is_replaced() {
    let fake = Fake::new();
    let home = TempDir::new().unwrap();
    let run = || {
        let output = cli(&home, &["files"], &vars(&fake.url), "");
        ok(&output);
        assert_eq!(err(&output), "");
    };
    run();
    let intact = fs::read_to_string(cache(&home)).unwrap();
    let stored: Value = serde_json::from_str(&intact).unwrap();
    let with = |field: &str, value: Value| {
        let mut damaged = stored.clone();
        damaged["tokens"][0][field] = value;
        damaged.to_string()
    };
    let mut damages = vec![
        String::new(),
        intact[..intact.len() / 2].to_owned(),
        "\u{0}\u{1}".into(),
        "[]".into(),
        with("access_token", json!("")),
        with("access_token", json!("two\r\nlines")),
        with("access_token", json!("service-token-0")),
    ];
    for field in stored["tokens"][0].as_object().unwrap().keys() {
        damages.push(with(field, json!(5)));
        damages.push(with(field, Value::Null));
        let mut without = stored.clone();
        without["tokens"][0].as_object_mut().unwrap().remove(field);
        damages.push(without.to_string());
    }
    // The intact file is used, so what follows fails for its damage alone.
    fs::write(cache(&home), stored.to_string()).unwrap();
    run();
    assert_eq!(fake.token_requests(), 1);
    for (index, text) in damages.iter().enumerate() {
        fs::write(cache(&home), text).unwrap();
        run();
        run();
        assert_eq!(fake.token_requests(), index + 2, "{text}");
    }
    assert!(
        !fake
            .bearers("/api/v1/files")
            .contains(&"Bearer service-token-0".into())
    );
    // Something that cannot be replaced: every command gets its own token.
    let home = TempDir::new().unwrap();
    fs::create_dir(cache(&home)).unwrap();
    let before = fake.token_requests();
    for _ in 0..2 {
        let output = cli(&home, &["files"], &vars(&fake.url), "");
        ok(&output);
        assert!(err(&output).contains("could not be saved"));
    }
    assert_eq!(fake.token_requests(), before + 2);
}

#[test]
fn commands_running_at_once_share_one_token_per_client() {
    let fake = Fake::new();
    fake.with(|s| s.pause = Duration::from_millis(200));
    let home = TempDir::new().unwrap();
    let round = || {
        thread::scope(|scope| {
            let runs: Vec<_> = (0..8)
                .map(|n| {
                    let mut vars = vars(&fake.url);
                    vars[1].1 = [ID, OTHER_ID][n % 2];
                    let home = &home;
                    scope.spawn(move || cli(home, &["files"], &vars, ""))
                })
                .collect();
            for run in runs {
                ok(&run.join().unwrap());
            }
        });
    };
    round();
    assert_eq!(fake.token_requests(), 2);
    fake.revoke_tokens();
    round();
    assert_eq!(fake.token_requests(), 4);
}

#[test]
fn the_sdk_client_replaces_a_refused_token_too() {
    let fake = Fake::new();
    let home = TempDir::new().unwrap();
    let path = home.path().join("sdk.json");
    let config = json!({"default_env": "dev", "environments": [
        {"name": "dev", "base_url": fake.url, "api_key": null}
    ]});
    fs::write(&path, config.to_string()).unwrap();
    let argv: Vec<String> = [
        "--env",
        "dev",
        "--config",
        path.to_str().unwrap(),
        "--client-id",
        ID,
        "--client-secret",
        SECRET,
    ]
    .map(String::from)
    .into();
    let args = Args::parse(&argv);
    let sdk = Client::new(&args).unwrap().account_client(&args).unwrap();
    assert_eq!(sdk.account_slug(), None);
    fake.revoke_tokens();
    let response: Value = block_on(sdk.get_json("/api/v1/files")).unwrap();
    assert_eq!(response, json!({"data": []}));
    assert_eq!(
        fake.bearers("/api/v1/files"),
        ["Bearer service-token-1", "Bearer service-token-2"]
    );
}

#[test]
fn a_cached_token_is_found_only_with_the_secret_it_was_issued_for() {
    const ROTATED: &str = "gbsa_sec_do-not-show-the-next-one";
    let fake = Fake::new();
    let home = TempDir::new().unwrap();
    let run = |secret: &'static str| {
        let mut vars = vars(&fake.url);
        vars[2].1 = secret;
        cli(&home, &["files"], &vars, "")
    };
    ok(&run(SECRET));
    failed(&run("gbsa_sec_wrong"), "refused the OAuth client");
    assert_eq!(fake.token_requests(), 2);
    assert_eq!(fake.seen("/api/v1/files").len(), 1);
    // The wrong one did not cost the right one its token.
    ok(&run(SECRET));
    assert_eq!(fake.token_requests(), 2);

    fake.with(|s| s.secret = ROTATED);
    ok(&run(ROTATED));
    ok(&run(ROTATED));
    assert_eq!(fake.token_requests(), 3);
    assert_eq!(
        fake.bearers("/api/v1/files").last().unwrap(),
        "Bearer service-token-2"
    );
    let text = fs::read_to_string(cache(&home)).unwrap();
    let stored: Value = serde_json::from_str(&text).unwrap();
    assert_eq!(stored["tokens"].as_array().unwrap().len(), 1);
    for secret in [SECRET, ROTATED] {
        let hash = Sha256::digest(secret);
        let hex: String = hash.iter().map(|b| format!("{b:02x}")).collect();
        for found in [secret, &hex, &URL_SAFE_NO_PAD.encode(hash)] {
            assert!(!text.contains(found), "{text}");
        }
    }
}

#[test]
fn a_slow_server_does_not_hold_up_commands_for_another() {
    let (slow, quick) = (Fake::new(), Fake::new());
    slow.with(|s| s.pause = Duration::from_secs(3));
    let home = TempDir::new().unwrap();
    let run = |fake: &Fake| ok(&cli(&home, &["files"], &vars(&fake.url), ""));
    thread::scope(|scope| {
        let waiting = scope.spawn(|| run(&slow));
        while slow.token_requests() == 0 {
            thread::sleep(Duration::from_millis(5));
        }
        run(&quick);
        assert!(!waiting.is_finished());
    });
    // Each kept its token, though the quick one saved in the meantime.
    run(&slow);
    run(&quick);
    assert_eq!((slow.token_requests(), quick.token_requests()), (1, 1));
}

#[test]
fn the_sdk_client_says_why_there_is_no_new_token() {
    // In a process of its own, so that its stderr can be read.
    if std::env::var_os("SDK_TEST_REQUEST").is_some() {
        let args = Args::parse(&[]);
        let sdk = Client::new(&args).unwrap().account_client(&args).unwrap();
        assert!(block_on(sdk.get_json::<Value>("/api/v1/files")).is_err());
        return;
    }
    let fake = Fake::new();
    let home = TempDir::new().unwrap();
    ok(&cli(&home, &["files"], &vars(&fake.url), ""));
    fake.revoke_tokens();
    fake.answer("/oauth/token", 401, json!({"error": "invalid_client"}));
    let output = std::process::Command::new(std::env::current_exe().unwrap())
        .args([
            "--exact",
            "the_sdk_client_says_why_there_is_no_new_token",
            "--nocapture",
        ])
        .env_clear()
        .env("HOME", home.path())
        .env("USERPROFILE", home.path())
        .env("SDK_TEST_REQUEST", "1")
        .envs(vars(&fake.url).map(|(suffix, value)| (common::var(suffix), value)))
        .output()
        .unwrap();
    ok(&output);
    assert!(
        err(&output).contains("refused the OAuth client"),
        "{}",
        err(&output)
    );
    assert_eq!(
        fake.bearers("/api/v1/files"),
        ["Bearer service-token-1", "Bearer service-token-1"]
    );
    assert_eq!(fake.token_requests(), 2);
}

#[test]
fn show_names_the_client_but_not_its_secret() {
    let home = TempDir::new().unwrap();
    let output = cli(&home, &["configure", "show"], &vars("http://var"), "");
    ok(&output);
    let text = String::from_utf8_lossy(&output.stdout).into_owned();
    assert!(text.contains(ID) && text.contains("CLIENT_SECRET: (set)"));
}
