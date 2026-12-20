//! Signing in as a person: OAuth 2.1 authorization code with PKCE, a callback
//! on this computer, token renewal and revocation.

use crate::{
    APP, NAME,
    args::{Args, FlagKind, FlagSpec},
    client::Client,
    config::{self, Config, Login, OauthClient, StoredLogin},
    output::{self, Error},
    request,
};
use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
use goodbase_client::ACCOUNT_HEADER;
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::{
    io::{Read, Write},
    net::{Ipv4Addr, SocketAddr, TcpListener, TcpStream},
    process::{Command, Stdio},
    sync::mpsc,
    thread,
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};
use ureq::http::{HeaderMap, HeaderName, HeaderValue};

/// The path under the server's URL that names the API as an OAuth resource.
pub(crate) const RESOURCE: &str = "/api/v1";
/// The server matches a loopback redirect by host and path and ignores the
/// port. This is the path of its shared loopback client.
const CALLBACK: &str = "/callback";
pub(crate) const DEFAULT_SCOPES: &str = "api:read api:write";
const DEFAULT_WAIT: u32 = 300;
const RENEW_BEFORE_EXPIRY_SECS: u64 = 30;
const MAX_BODY: u64 = 1_048_576;
const MAX_CALLBACK: usize = 16_384;
const CALLBACK_TIMEOUT: Duration = Duration::from_secs(5);

pub const LOGIN_FLAGS: &[FlagSpec] = &[
    value("--scopes"),
    value("--account"),
    value("--url"),
    value("--wait"),
    FlagSpec {
        name: "--no-browser",
        kind: FlagKind::Switch,
        required: false,
        repeatable: false,
        help: "",
    },
];

const fn value(name: &'static str) -> FlagSpec {
    FlagSpec {
        name,
        kind: FlagKind::Value,
        required: false,
        repeatable: false,
        help: "",
    }
}

/// The transport for OAuth requests. It never follows a redirect, and its
/// errors name the server only, never what was sent.
pub(crate) struct Http {
    agent: ureq::Agent,
    headers: HeaderMap,
}

pub(crate) struct Reply {
    status: u16,
    body: Value,
}

impl Reply {
    pub(crate) fn ok(&self) -> bool {
        (200..300).contains(&self.status)
    }
    pub(crate) fn code(&self) -> Option<&str> {
        self.body["error"].as_str().filter(|code| {
            (1..=64).contains(&code.len())
                && code.bytes().all(|b| b.is_ascii_lowercase() || b == b'_')
        })
    }
    pub(crate) fn refused(&self, what: &str) -> Error {
        let code = self.code().map(|c| format!(" {c}")).unwrap_or_default();
        format!("{what}: the server answered {}{code}.", self.status).into()
    }
}

pub(crate) enum Body<'a> {
    None,
    Form(&'a [(&'a str, &'a str)]),
    Json(Value),
}

impl Http {
    pub(crate) fn new(agent: ureq::Agent, mut headers: HeaderMap) -> Self {
        // A custom Authorization header would be read as client credentials.
        // The others describe the body of the command's own request.
        for name in [
            "authorization",
            "content-type",
            "content-encoding",
            "idempotency-key",
        ] {
            headers.remove(name);
        }
        Self { agent, headers }
    }

    pub(crate) fn send(
        &self,
        url: &str,
        body: Body,
        bearer: Option<&str>,
        account: Option<&str>,
    ) -> Result<Reply, Error> {
        let server = url.split('/').take(3).collect::<Vec<_>>().join("/");
        let mut headers = self.headers.clone();
        headers.insert("accept", HeaderValue::from_static("application/json"));
        if let Some(token) = bearer {
            let mut value = HeaderValue::from_str(&format!("Bearer {token}"))
                .map_err(|_| "the server sent a token that cannot be used.")?;
            value.set_sensitive(true);
            headers.insert("authorization", value);
        }
        if let Some(account) = account {
            let name = HeaderName::from_bytes(ACCOUNT_HEADER.as_bytes())
                .expect("ACCOUNT_HEADER is a valid HTTP header name");
            let value = HeaderValue::from_str(account)
                .map_err(|_| "the account slug cannot be sent in an HTTP header.")?;
            headers.insert(name, value);
        }
        let (method, kind, bytes) = match body {
            Body::None => ("GET", None, Vec::new()),
            Body::Form(fields) => (
                "POST",
                Some("application/x-www-form-urlencoded"),
                form(fields).into_bytes(),
            ),
            Body::Json(value) => (
                "POST",
                Some("application/json"),
                value.to_string().into_bytes(),
            ),
        };
        let mut builder = ureq::http::Request::builder().method(method).uri(url);
        let invalid = || Error::from(format!("the server URL is not valid: {server}."));
        *builder.headers_mut().ok_or_else(invalid)? = headers;
        let result = match kind {
            None => self.agent.run(builder.body(()).map_err(|_| invalid())?),
            Some(kind) => self.agent.run(
                builder
                    .header("content-type", kind)
                    .body(&bytes[..])
                    .map_err(|_| invalid())?,
            ),
        };
        let mut response = result.map_err(|e| format!("request to {server} failed: {e}"))?;
        let status = response.status().as_u16();
        if (300..400).contains(&status) {
            return Err(format!("{server} answered with a redirect. Check the base URL.").into());
        }
        let bytes = response
            .body_mut()
            .with_config()
            .limit(MAX_BODY)
            .read_to_vec()
            .map_err(|e| format!("could not read the response from {server}: {e}"))?;
        Ok(Reply {
            status,
            body: serde_json::from_slice(&bytes).unwrap_or(Value::Null),
        })
    }
}

pub(crate) struct Server {
    authorize: String,
    pub(crate) token: String,
    revoke: String,
    register: Option<String>,
}

/// Reads the server's metadata. Codes and tokens are only ever sent to an
/// endpoint found here, so each must belong to the server asked for.
pub(crate) fn discover(http: &Http, base: &str) -> Result<Server, Error> {
    require_secure(base)?;
    let url = format!("{base}/.well-known/oauth-authorization-server");
    let reply = http.send(&url, Body::None, None, None)?;
    if reply.status == 404 {
        return Err(format!(
            "{base} does not offer sign-in. Use an API key: '{NAME} configure --env <name> --url {base} --api-key <key>'."
        )
        .into());
    }
    if !reply.ok() {
        return Err(reply.refused("could not read the server's sign-in settings"));
    }
    let data = &reply.body;
    let issuer = data["issuer"]
        .as_str()
        .ok_or("the server's sign-in settings are not valid.")?;
    if issuer != base {
        return Err(format!(
            "{base} says its address is {}. Use that address as the server URL if you trust it.",
            printable(issuer)
        )
        .into());
    }
    if !data["code_challenge_methods_supported"]
        .as_array()
        .is_some_and(|methods| methods.iter().any(|m| m == "S256"))
    {
        return Err("the server does not support PKCE with S256.".into());
    }
    let endpoint = |name: &str| {
        data[name]
            .as_str()
            .filter(|url| {
                url.strip_prefix(base)
                    .is_some_and(|rest| rest.starts_with('/'))
                    && url.bytes().all(|b| b.is_ascii_graphic())
                    && !url.contains(['?', '#'])
            })
            .map(str::to_owned)
    };
    let required = |name: &str| {
        endpoint(name)
            .ok_or_else(|| Error::from(format!("the server's {name} is missing or elsewhere.")))
    };
    Ok(Server {
        authorize: required("authorization_endpoint")?,
        token: required("token_endpoint")?,
        revoke: required("revocation_endpoint")?,
        register: endpoint("registration_endpoint"),
    })
}

pub(crate) fn require_secure(base: &str) -> Result<(), Error> {
    if secure(base) {
        return Ok(());
    }
    Err(format!(
        "signing in needs https, or http on this computer. {} has neither.",
        printable(base)
    )
    .into())
}

/// Whether tokens can travel to `base` unseen: over TLS, or not at all.
fn secure(base: &str) -> bool {
    let Ok(uri) = base.parse::<ureq::http::Uri>() else {
        return false;
    };
    let Some(authority) = uri.authority() else {
        return false;
    };
    if authority.as_str().contains('@') || uri.query().is_some() {
        return false;
    }
    let host = authority.host().to_ascii_lowercase();
    match uri.scheme_str() {
        Some("https") => true,
        Some("http") => {
            host == "localhost"
                || host.ends_with(".localhost")
                || host == "[::1]"
                || host.parse::<Ipv4Addr>().is_ok_and(|ip| ip.is_loopback())
        }
        _ => false,
    }
}

/// Checks the scopes against the ones the API offers, so a typo is reported
/// here and not on a browser page while this command waits.
fn check_scopes(http: &Http, base: &str, scopes: &[String]) -> Result<(), Error> {
    let url = format!("{base}/.well-known/oauth-protected-resource{RESOURCE}");
    let reply = http.send(&url, Body::None, None, None)?;
    let offered: Vec<&str> = match reply.body["scopes_supported"].as_array() {
        Some(names) if reply.ok() => names.iter().filter_map(Value::as_str).collect(),
        _ => return Ok(()),
    };
    match scopes.iter().find(|s| !offered.contains(&s.as_str())) {
        None => Ok(()),
        Some(unknown) => Err(format!(
            "the server has no scope {}. It offers: {}.",
            printable(unknown),
            printable(&offered.join(", "))
        )
        .into()),
    }
}

fn client_id(http: &Http, server: &Server, earlier: Option<&str>) -> Result<String, Error> {
    for id in [Some(APP.oauth_client_id), earlier].into_iter().flatten() {
        if !id.is_empty() && client_exists(http, server, id)? {
            return Ok(id.to_owned());
        }
    }
    let endpoint = server
        .register
        .as_deref()
        .ok_or("the server has no client for this CLI and does not register new ones.")?;
    let reply = http.send(
        endpoint,
        Body::Json(json!({
            "client_name": format!("{} CLI", APP.product_name),
            "redirect_uris": [format!("http://127.0.0.1{CALLBACK}")],
            "grant_types": ["authorization_code", "refresh_token"],
            "response_types": ["code"],
            "token_endpoint_auth_method": "none"
        })),
        None,
        None,
    )?;
    if !reply.ok() {
        return Err(reply.refused("could not register this CLI"));
    }
    reply.body["client_id"]
        .as_str()
        .filter(|id| visible(id))
        .map(str::to_owned)
        .ok_or_else(|| "the server's registration response is not valid.".into())
}

/// The authorize page reports an unknown client in the browser only. The token
/// endpoint says so here, before it looks at the code, which is made up.
fn client_exists(http: &Http, server: &Server, id: &str) -> Result<bool, Error> {
    let redirect = format!("http://127.0.0.1{CALLBACK}");
    let reply = http.send(
        &server.token,
        Body::Form(&[
            ("grant_type", "authorization_code"),
            ("client_id", id),
            ("code", "client-check"),
            ("code_verifier", "client-check"),
            ("redirect_uri", &redirect),
        ]),
        None,
        None,
    )?;
    match (reply.status, reply.code()) {
        (_, Some("invalid_client")) => Ok(false),
        (400, _) => Ok(true),
        _ => Err(reply.refused("could not check the sign-in client")),
    }
}

pub(crate) struct Tokens {
    pub(crate) access: String,
    refresh: Option<String>,
    pub(crate) expires_at: u64,
    scopes: Option<Vec<String>>,
}

pub(crate) fn tokens(reply: &Reply, asked_at: u64) -> Result<Tokens, Error> {
    let data = &reply.body;
    let token = |name: &str| data[name].as_str().filter(|t| visible(t)).map(String::from);
    let bearer = data["token_type"]
        .as_str()
        .is_some_and(|kind| kind.eq_ignore_ascii_case("bearer"));
    let (Some(access), Some(lifetime), true) =
        (token("access_token"), data["expires_in"].as_u64(), bearer)
    else {
        return Err("the server's token response is not valid.".into());
    };
    Ok(Tokens {
        access,
        refresh: token("refresh_token"),
        expires_at: asked_at.saturating_add(lifetime),
        scopes: data["scope"].as_str().map(scope_list),
    })
}

pub(crate) fn visible(text: &str) -> bool {
    (1..=4096).contains(&text.len()) && text.bytes().all(|b| b.is_ascii_graphic())
}

/// Text from outside, safe to show in a terminal.
pub(crate) fn printable(text: &str) -> String {
    text.chars().filter(|c| !c.is_control()).take(200).collect()
}

pub(crate) fn scope_list(text: &str) -> Vec<String> {
    let mut scopes: Vec<String> = Vec::new();
    for scope in text
        .split(|c: char| c.is_whitespace() || c == ',')
        .filter(|s| !s.is_empty())
    {
        if !scopes.iter().any(|known| known == scope) {
            scopes.push(scope.into());
        }
    }
    scopes
}

pub(crate) fn now() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |d| d.as_secs())
}

pub(crate) fn outlasts_renewal(expires_at: u64) -> bool {
    expires_at > now().saturating_add(RENEW_BEFORE_EXPIRY_SECS)
}

fn random() -> Result<String, Error> {
    let mut bytes = [0u8; 32];
    getrandom::fill(&mut bytes).map_err(|_| "the system's random source failed.")?;
    Ok(URL_SAFE_NO_PAD.encode(bytes))
}

fn challenge(verifier: &str) -> String {
    URL_SAFE_NO_PAD.encode(Sha256::digest(verifier))
}

fn form(fields: &[(&str, &str)]) -> String {
    let encode = |text: &str| -> String {
        text.bytes()
            .map(|b| match b {
                b'-' | b'.' | b'_' | b'~' => char::from(b).to_string(),
                _ if b.is_ascii_alphanumeric() => char::from(b).to_string(),
                _ => format!("%{b:02X}"),
            })
            .collect()
    };
    fields
        .iter()
        .map(|(name, value)| format!("{}={}", encode(name), encode(value)))
        .collect::<Vec<_>>()
        .join("&")
}

fn decode(text: &str) -> Option<String> {
    let mut bytes = Vec::with_capacity(text.len());
    let mut rest = text.bytes();
    while let Some(byte) = rest.next() {
        bytes.push(match byte {
            b'+' => b' ',
            b'%' => {
                let digit = |b: u8| char::from(b).to_digit(16);
                (digit(rest.next()?)? * 16 + digit(rest.next()?)?) as u8
            }
            other => other,
        });
    }
    String::from_utf8(bytes).ok()
}

#[derive(Debug, PartialEq)]
enum Callback {
    Code(String),
    Refused(String),
    /// Not the answer to this sign-in. Another page can reach this port, so
    /// such a request must not end the wait.
    Unrelated,
}

fn read_callback(head: &str, port: u16, state: &str, issuer: &str) -> Callback {
    let mut lines = head.split("\r\n");
    let mut line = lines.next().unwrap_or_default().split(' ');
    let (Some("GET"), Some(target)) = (line.next(), line.next()) else {
        return Callback::Unrelated;
    };
    let host = format!("127.0.0.1:{port}");
    let hosts: Vec<&str> = lines
        .filter_map(|line| line.split_once(':'))
        .filter(|(name, _)| name.eq_ignore_ascii_case("host"))
        .map(|(_, value)| value.trim())
        .collect();
    let Some((CALLBACK, query)) = target.split_once('?') else {
        return Callback::Unrelated;
    };
    if hosts != [host.as_str()] {
        return Callback::Unrelated;
    }
    let mut fields: Vec<(&str, String)> = Vec::new();
    for pair in query.split('&').filter(|pair| !pair.is_empty()) {
        let (name, value) = pair.split_once('=').unwrap_or((pair, ""));
        let Some(value) = decode(value) else {
            return Callback::Unrelated;
        };
        if fields.iter().any(|(known, _)| *known == name) {
            return Callback::Unrelated;
        }
        fields.push((name, value));
    }
    let field = |name: &str| {
        fields
            .iter()
            .find(|(known, _)| *known == name)
            .map(|(_, value)| value.as_str())
    };
    // The digests are compared, so timing says nothing about the state.
    if field("state").map(Sha256::digest) != Some(Sha256::digest(state)) {
        return Callback::Unrelated;
    }
    if field("iss") != Some(issuer) {
        return Callback::Refused("the answer came from another server.".into());
    }
    match (field("error"), field("code")) {
        (Some("access_denied"), _) => Callback::Refused("access was denied in the browser.".into()),
        (Some(error), _) => Callback::Refused(format!("the server answered {}.", printable(error))),
        (None, Some(code)) if visible(code) => Callback::Code(code.into()),
        _ => Callback::Refused("the server sent no code.".into()),
    }
}

fn answer(mut stream: TcpStream, port: u16, state: &str, issuer: &str) -> Callback {
    let started = Instant::now();
    // Some systems pass on the listener's nonblocking mode.
    let _ = stream.set_nonblocking(false);
    let _ = stream.set_write_timeout(Some(CALLBACK_TIMEOUT));
    let mut bytes = Vec::new();
    let mut buffer = [0; 2048];
    while !bytes.windows(4).any(|w| w == b"\r\n\r\n") {
        let left = CALLBACK_TIMEOUT.saturating_sub(started.elapsed());
        if left.is_zero()
            || bytes.len() > MAX_CALLBACK
            || stream.set_read_timeout(Some(left)).is_err()
        {
            return Callback::Unrelated;
        }
        match stream.read(&mut buffer) {
            Ok(count @ 1..) => bytes.extend_from_slice(&buffer[..count]),
            _ => return Callback::Unrelated,
        }
    }
    let result = read_callback(&String::from_utf8_lossy(&bytes), port, state, issuer);
    let (status, text) = match &result {
        Callback::Code(_) => (
            "200 OK",
            "You can close this page and return to the terminal.",
        ),
        Callback::Refused(_) => (
            "400 Bad Request",
            "Sign-in did not finish. Return to the terminal for details.",
        ),
        Callback::Unrelated => ("404 Not Found", "Nothing here."),
    };
    let page = format!(
        "<!doctype html><html lang=\"en\"><meta charset=\"utf-8\">\
         <title>Command-line sign-in</title><p>{text}</p></html>"
    );
    let _ = write!(
        stream,
        "HTTP/1.1 {status}\r\nContent-Type: text/html; charset=utf-8\r\n\
         Content-Length: {}\r\nCache-Control: no-store\r\nReferrer-Policy: no-referrer\r\n\
         Content-Security-Policy: default-src 'none'\r\nConnection: close\r\n\r\n{page}",
        page.len()
    );
    let _ = stream.flush();
    result
}

/// Waits for the browser. Each connection gets its own thread, because
/// browsers open spare ones that never send anything.
fn wait_for_code(
    listener: &TcpListener,
    state: &str,
    issuer: &str,
    wait: Duration,
) -> Result<String, Error> {
    let port = listener.local_addr()?.port();
    listener.set_nonblocking(true)?;
    let (sender, results) = mpsc::channel();
    let deadline = Instant::now() + wait;
    while Instant::now() < deadline {
        if let Ok((stream, _)) = listener.accept() {
            let (sender, state, issuer) = (sender.clone(), state.to_owned(), issuer.to_owned());
            thread::spawn(move || sender.send(answer(stream, port, &state, &issuer)));
        }
        match results.recv_timeout(Duration::from_millis(20)) {
            Ok(Callback::Code(code)) => return Ok(code),
            Ok(Callback::Refused(reason)) => {
                return Err(format!("sign-in did not finish: {reason}").into());
            }
            _ => {}
        }
    }
    Err(format!("no sign-in arrived within {} seconds.", wait.as_secs()).into())
}

/// Opens the page without a shell, so nothing in the URL is interpreted.
fn open_browser(url: &str) -> bool {
    let mut command = if cfg!(target_os = "macos") {
        Command::new("open")
    } else if cfg!(windows) {
        let mut command = Command::new("rundll32");
        command.arg("url.dll,FileProtocolHandler");
        command
    } else {
        Command::new("xdg-open")
    };
    command
        .arg(url)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .is_ok()
}

pub fn login(args: &Args) -> Result<(), Error> {
    args.validate(
        "login",
        |flag| LOGIN_FLAGS.iter().any(|f| f.name == flag),
        0,
    )?;
    let scopes = scope_list(args.flag("--scopes").unwrap_or(DEFAULT_SCOPES));
    if scopes.is_empty() {
        return Err("--scopes requires at least one scope.".into());
    }
    let wait = match args.flag("--wait") {
        None => DEFAULT_WAIT,
        Some(text) => text
            .parse()
            .ok()
            .filter(|seconds| (1..=3600).contains(seconds))
            .ok_or("--wait requires 1 to 3600 seconds.")?,
    };
    let wanted = match args.flag("--account") {
        None => None,
        Some(slug) => {
            Some(config::clean(Some(slug)).ok_or("--account requires a non-empty slug.")?)
        }
    };
    let path = config::config_path(args)?;
    let stored = Config::load_at(&path)?;
    let name = args
        .flag("--env")
        .or(stored.default_env.as_deref())
        .unwrap_or("default")
        .to_owned();
    let env = stored.get(&name);
    let (_, url) = config::variable("URL");
    let base = config::clean(args.flag("--url"))
        .or(config::clean(url.as_deref()))
        .or(config::clean(env.and_then(|env| env.base_url.as_deref())))
        .ok_or_else(|| {
            format!(
                "no base URL for environment '{name}'. Add one with '{NAME} login --url <url>'."
            )
        })?
        .trim_end_matches('/')
        .to_owned();
    let http = Client::new(args)?.oauth();

    let server = discover(&http, &base)?;
    check_scopes(&http, &base, &scopes)?;
    let earlier = env.and_then(|env| env.registered_client(&base));
    let client_id = client_id(&http, &server, earlier)?;

    let listener = TcpListener::bind(SocketAddr::from((Ipv4Addr::LOCALHOST, 0)))?;
    let redirect = format!(
        "http://127.0.0.1:{}{CALLBACK}",
        listener.local_addr()?.port()
    );
    let (verifier, state) = (random()?, random()?);
    let resource = format!("{base}{RESOURCE}");
    let url = format!(
        "{}?{}",
        server.authorize,
        form(&[
            ("response_type", "code"),
            ("client_id", &client_id),
            ("redirect_uri", &redirect),
            ("scope", &scopes.join(" ")),
            ("state", &state),
            ("code_challenge", &challenge(&verifier)),
            ("code_challenge_method", "S256"),
            ("resource", &resource),
        ])
    );
    eprintln!("Open this page on this computer to sign in:\n\n  {url}\n");
    if !args.switch("--no-browser") && !open_browser(&url) {
        eprintln!("The browser could not be opened. Open the page yourself.");
    }
    let code = wait_for_code(&listener, &state, &base, Duration::from_secs(wait.into()))?;
    drop(listener);

    let asked_at = now();
    let reply = http.send(
        &server.token,
        Body::Form(&[
            ("grant_type", "authorization_code"),
            ("client_id", &client_id),
            ("code", &code),
            ("code_verifier", &verifier),
            ("redirect_uri", &redirect),
            ("resource", &resource),
        ]),
        None,
        None,
    )?;
    if !reply.ok() {
        return Err(reply.refused("sign-in failed"));
    }
    let tokens = tokens(&reply, asked_at)?;
    let mut login = Login {
        base_url: base.clone(),
        client_id,
        access_token: tokens.access,
        refresh_token: tokens.refresh,
        expires_at: tokens.expires_at,
        scopes: tokens.scopes.unwrap_or(scopes),
        grant_id: None,
        account: None,
    };
    let (previous, dropped_key) = match select_account_and_grant(&http, &mut login, wanted, env)
        .and_then(|()| save(&path, &name, &base, args.flag("--url").is_some(), &login))
    {
        Ok(saved) => saved,
        Err(error) => {
            // Nothing stored these tokens, so nothing could revoke them later.
            let _ = revoke(&http, &login);
            return Err(error);
        }
    };
    report(&name, &login)?;
    if let Some(note) = dropped_key {
        eprintln!("Note: {note}");
    }
    if let Some(previous) = previous {
        if previous.base_url != login.base_url {
            eprintln!(
                "Note: the earlier sign-in to {} was replaced here but is still valid there.",
                previous.base_url
            );
        } else if revoke(&http, &previous).is_err() {
            eprintln!("Note: the earlier sign-in was replaced here but could not be revoked.");
        }
    }
    let (variable, key) = config::variable("API_KEY");
    if config::clean(key.as_deref()).is_some() {
        eprintln!("Note: {variable} is set and is used instead of this sign-in.");
    } else {
        let (variable, id) = config::variable("CLIENT_ID");
        if config::clean(id.as_deref()).is_some() {
            eprintln!("Note: {variable} is set and is used instead of this sign-in.");
        }
    }
    Ok(())
}

fn select_account_and_grant(
    http: &Http,
    login: &mut Login,
    wanted: Option<&str>,
    env: Option<&config::Environment>,
) -> Result<(), Error> {
    let get = |path: &str, account: Option<&str>| {
        let url = format!("{}{}{path}", login.base_url, request::PREFIX);
        http.send(&url, Body::None, Some(&login.access_token), account)
    };
    let reply = get("/accounts", None)?;
    let account = match reply.body["data"].as_array() {
        Some(accounts) if reply.ok() => {
            let slugs: Vec<&str> = accounts.iter().filter_map(|a| a["slug"].as_str()).collect();
            let earlier = env
                .and_then(|env| env.oauth.as_ref())
                .filter(|old| old.base_url == login.base_url)
                .and_then(|old| old.account.as_deref());
            match (wanted, slugs.as_slice()) {
                (Some(slug), _) if !slugs.contains(&slug) => {
                    return Err(format!(
                        "you are not a member of an active account '{}'. Your accounts: {}.",
                        printable(slug),
                        if slugs.is_empty() {
                            "none".into()
                        } else {
                            printable(&slugs.join(", "))
                        }
                    )
                    .into());
                }
                (Some(slug), _) => Some(slug.to_owned()),
                (None, [only]) => Some((*only).to_owned()),
                (None, _) => earlier.filter(|s| slugs.contains(s)).map(str::to_owned),
            }
        }
        // A sign-in without api:read may not list accounts.
        _ => wanted.map(str::to_owned),
    };
    let grant_id = account.as_deref().and_then(|account| {
        let reply = get("/me", Some(account)).ok().filter(Reply::ok)?;
        let id = reply.body["data"]["credential"]["grant_id"].as_str()?;
        visible(id).then(|| id.to_owned())
    });
    login.account = account;
    login.grant_id = grant_id;
    Ok(())
}

/// Stores the sign-in. Returns the one it replaces, and a note when the stored
/// API key was removed.
fn save(
    path: &std::path::Path,
    name: &str,
    base: &str,
    replace_url: bool,
    login: &Login,
) -> Result<(Option<Login>, Option<String>), Error> {
    let _lock = config::lock(path)?;
    let mut config = Config::load_at(path)?;
    let has_url = config
        .get(name)
        .is_some_and(|env| config::clean(env.base_url.as_deref()).is_some());
    let url = (replace_url || !has_url).then(|| base.to_owned());
    let dropped_key = config.set(name, url, None);
    let env = config
        .get_mut(name)
        .ok_or("the environment could not be saved.")?;
    let previous = env.oauth.replace(login.clone());
    env.oauth_client = None;
    config.save_at(path)?;
    Ok((previous, dropped_key))
}

fn report(name: &str, login: &Login) -> Result<(), Error> {
    let mut text = format!(
        "Signed in to {} for environment '{name}'.\nScopes:  {}\n",
        login.base_url,
        printable(&login.scopes.join(" "))
    );
    match &login.account {
        Some(account) => text += &format!("Account: {}\n", printable(account)),
        None => {
            text += &format!(
                "No account is selected. Pass --account <slug>, set {}_ACCOUNT, or sign in again \
                 with --account. List yours with '{NAME} accounts'.\n",
                config::prefix()
            );
        }
    }
    if let Some(grant) = &login.grant_id {
        text += &format!("Grant:   {grant}\n");
    }
    output::write(text)
}

pub fn logout(args: &Args) -> Result<(), Error> {
    args.validate("logout", |_| false, 0)?;
    let path = config::config_path(args)?;
    let stored = Config::load_at(&path)?;
    let name = args
        .flag("--env")
        .or(stored.default_env.as_deref())
        .unwrap_or("default")
        .to_owned();
    if args.flag("--env").is_some() && stored.get(&name).is_none() {
        return Err(format!("no environment '{name}' found.").into());
    }
    let http = Client::new(args)?.oauth();
    // Taking the sign-in under the lock means that a renewal in another
    // process either finished, and its tokens are the ones revoked, or finds
    // nothing to renew.
    let login = {
        let _lock = config::lock(&path)?;
        let mut config = Config::load_at(&path)?;
        let login = config.get_mut(&name).and_then(|env| {
            let login = env.oauth.take()?;
            // Servers limit registrations, so the next sign-in reuses it.
            if login.client_id != APP.oauth_client_id {
                env.oauth_client = Some(OauthClient {
                    base_url: login.base_url.clone(),
                    client_id: login.client_id.clone(),
                });
            }
            Some(login)
        });
        if login.is_some() {
            config.save_at(&path)?;
        }
        login
    };
    let Some(login) = login else {
        return output::write(format!("Environment '{name}' is not signed in.\n"));
    };
    if let Err(error) = revoke(&http, &login) {
        let reason = match error {
            Error::Message(text) | Error::Usage(text) => text,
        };
        return Err(format!(
            "the tokens were removed from this computer, but the server may still accept them. \
             Disconnect this app in your settings at {}. ({reason})",
            login.base_url
        )
        .into());
    }
    output::write(format!("Signed out of environment '{name}'.\n"))
}

/// Revokes the whole grant. The refresh token alone does that while it is
/// valid; the access token covers a refresh token that has expired. Both are
/// tried whatever happens to the first, because the caller no longer has them.
fn revoke(http: &Http, login: &Login) -> Result<(), Error> {
    let server = discover(http, &login.base_url)?;
    let revoke = |token: &str, hint: &str| {
        let reply = http.send(
            &server.revoke,
            Body::Form(&[
                ("client_id", &login.client_id),
                ("token", token),
                ("token_type_hint", hint),
            ]),
            None,
            None,
        )?;
        if !reply.ok() {
            return Err(reply.refused("could not revoke the sign-in"));
        }
        Ok(())
    };
    let refresh = match &login.refresh_token {
        Some(token) => revoke(token, "refresh_token"),
        None => Ok(()),
    };
    let access = revoke(&login.access_token, "access_token");
    refresh.and(access)
}

pub(crate) enum Unusable {
    /// Only signing in again helps.
    SignIn(String),
    /// Trying again may help.
    Failed(Error),
}

impl From<Unusable> for Error {
    fn from(reason: Unusable) -> Self {
        match reason {
            Unusable::SignIn(why) => format!("{why} Run '{NAME} login' to sign in again.").into(),
            Unusable::Failed(error) => error,
        }
    }
}

/// An access token for `base` that is still valid, renewed and saved first
/// when needed.
pub(crate) fn access_token(
    http: &Http,
    stored: &StoredLogin,
    base: &str,
) -> Result<String, Unusable> {
    let usable = |login: &Login| -> Result<Option<String>, Unusable> {
        if login.base_url != base {
            return Err(Unusable::SignIn(format!(
                "the stored sign-in belongs to {}, not {}.",
                login.base_url,
                printable(base)
            )));
        }
        Ok(outlasts_renewal(login.expires_at).then(|| login.access_token.clone()))
    };
    if let Some(token) = usable(&stored.login)? {
        return Ok(token);
    }
    // A refresh token works once. Under the lock, whoever comes second finds
    // the renewed tokens in the file and does not spend the old one again.
    let _lock = config::lock(&stored.path).map_err(Unusable::Failed)?;
    let mut config = Config::load_at(&stored.path).map_err(Unusable::Failed)?;
    let Some(login) = config
        .get_mut(&stored.env)
        .and_then(|env| env.oauth.as_mut())
    else {
        return Err(Unusable::SignIn("this environment was signed out.".into()));
    };
    if let Some(token) = usable(login)? {
        return Ok(token);
    }
    let Some(refresh) = login.refresh_token.clone() else {
        return Err(Unusable::SignIn("the sign-in expired.".into()));
    };
    let server = discover(http, &login.base_url).map_err(Unusable::Failed)?;
    let asked_at = now();
    let reply = http
        .send(
            &server.token,
            Body::Form(&[
                ("grant_type", "refresh_token"),
                ("client_id", &login.client_id),
                ("refresh_token", &refresh),
                ("resource", &format!("{}{RESOURCE}", login.base_url)),
            ]),
            None,
            None,
        )
        .map_err(Unusable::Failed)?;
    if matches!(reply.code(), Some("invalid_grant" | "invalid_client")) {
        return Err(Unusable::SignIn(
            "the sign-in expired or was revoked.".into(),
        ));
    }
    if !reply.ok() {
        return Err(Unusable::Failed(
            reply.refused("could not renew the sign-in"),
        ));
    }
    let renewed = tokens(&reply, asked_at).map_err(Unusable::Failed)?;
    login.access_token = renewed.access.clone();
    login.expires_at = renewed.expires_at;
    if renewed.refresh.is_some() {
        login.refresh_token = renewed.refresh;
    }
    if let Some(scopes) = renewed.scopes {
        login.scopes = scopes;
    }
    // The server has replaced the old tokens already, so the new one is worth
    // using even when nothing can keep it.
    if config.save_at(&stored.path).is_err() {
        eprintln!(
            "Warning: the renewed sign-in could not be saved to {}. Run '{NAME} login' before the \
             next command.",
            stored.path.display()
        );
    }
    Ok(renewed.access)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_long_timeout_does_not_outlast_the_wait_for_the_lock() {
        let args = ["--timeout", "600"].map(String::from);
        let http = Client::new(&Args::parse(&args)).unwrap().oauth();
        let limit = http.agent.config().timeouts().global.unwrap();
        // A renewal reads the metadata, then asks for the token.
        assert!(limit * 2 < config::LOCK_WAIT, "{limit:?}");
    }
}
