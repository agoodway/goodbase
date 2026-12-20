//! OAuth 2.1 + PKCE browser handoff, loopback callback, and OS keychain storage.

use std::collections::BTreeMap;
use std::fmt;
use std::io;
use std::net::Ipv4Addr;
use std::sync::{Arc, Mutex};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use base64::Engine as _;
use base64::engine::general_purpose::URL_SAFE_NO_PAD;
use goodbase_client::{ApiError, HttpMethod, HttpRequest, HttpResponse, SessionTokens, Transport};
use rand::RngCore;
use rand::rngs::OsRng;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::watch;
use tokio::time::Instant;
use url::{Host, Url, form_urlencoded};

use crate::ServerPolicy;

/// Default OS keychain service identifier used by [`OsKeychainStore`].
pub const DEFAULT_KEYCHAIN_SERVICE: &str = "com.goodbase.desktop";

const MAX_CALLBACK_REQUEST_BYTES: usize = 16 * 1024;

const SUCCESS_CALLBACK_HTML: &str = concat!(
    "<!doctype html><html lang=\"en\"><head><meta charset=\"utf-8\">",
    "<title>Signed in to Goodbase</title>",
    "<style>body{font-family:system-ui,-apple-system,sans-serif;max-width:34rem;",
    "margin:4rem auto;padding:0 1.5rem;color:#111;line-height:1.5}</style></head>",
    "<body><h1>You can return to Goodbase now</h1>",
    "<p>Sign-in succeeded. You may close this browser tab.</p></body></html>"
);

const ERROR_CALLBACK_HTML: &str = concat!(
    "<!doctype html><html lang=\"en\"><head><meta charset=\"utf-8\">",
    "<title>Goodbase sign-in failed</title>",
    "<style>body{font-family:system-ui,-apple-system,sans-serif;max-width:34rem;",
    "margin:4rem auto;padding:0 1.5rem;color:#111;line-height:1.5}</style></head>",
    "<body><h1>Sign-in could not be completed</h1>",
    "<p>Return to Goodbase to try signing in again.</p></body></html>"
);

/// Outcome of validating a user-supplied server address under [`crate::ServerPolicy`].
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct ValidatedServer {
    pub origin: String,
}

impl ValidatedServer {
    /// Returns the normalized origin string without a trailing slash.
    pub fn origin(&self) -> &str {
        &self.origin
    }

    /// Returns the Goodbase API resource identifier (`<origin>/api/v1`).
    pub fn api_resource_url(&self) -> String {
        api_resource_url(&self.origin)
    }
}

/// Errors produced during server validation, OAuth 2.1 + PKCE sign-in,
/// token lifecycle calls, and credential storage.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum AuthError {
    InvalidServerUrl(String),
    LoopbackIo(String),
    OAuthCallback {
        error: String,
        description: Option<String>,
    },
    StateMismatch,
    MissingIssuer,
    IssuerMismatch {
        expected: String,
        actual: String,
    },
    MissingAuthorizationCode,
    TimedOut,
    Cancelled,
    BrowserLaunch(String),
    Api(ApiError),
    MalformedTokenResponse(String),
    CredentialStore(String),
}

impl fmt::Display for AuthError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::InvalidServerUrl(msg) => write!(f, "invalid server URL: {msg}"),
            Self::LoopbackIo(msg) => write!(f, "loopback callback error: {msg}"),
            Self::OAuthCallback {
                error,
                description: Some(desc),
            } => write!(f, "OAuth callback error ({error}): {desc}"),
            Self::OAuthCallback {
                error,
                description: None,
            } => write!(f, "OAuth callback error: {error}"),
            Self::StateMismatch => write!(f, "OAuth state mismatch"),
            Self::MissingIssuer => {
                write!(
                    f,
                    "OAuth callback did not include an issuer (iss) parameter"
                )
            }
            Self::IssuerMismatch { expected, actual } => write!(
                f,
                "OAuth issuer mismatch: expected '{expected}', got '{actual}'"
            ),
            Self::MissingAuthorizationCode => {
                write!(f, "OAuth callback did not include an authorization code")
            }
            Self::TimedOut => write!(f, "timed out waiting for browser sign-in callback"),
            Self::Cancelled => write!(f, "browser sign-in was cancelled"),
            Self::BrowserLaunch(msg) => write!(f, "failed to launch system browser: {msg}"),
            Self::Api(err) => write!(f, "OAuth API error: {err}"),
            Self::MalformedTokenResponse(msg) => write!(f, "malformed token response: {msg}"),
            Self::CredentialStore(msg) => write!(f, "credential store error: {msg}"),
        }
    }
}

impl std::error::Error for AuthError {
    fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
        match self {
            Self::Api(err) => Some(err),
            _ => None,
        }
    }
}

impl From<ApiError> for AuthError {
    fn from(err: ApiError) -> Self {
        Self::Api(err)
    }
}

/// Normalizes a server origin string by stripping any trailing slashes.
pub fn normalize_base_url(base_url: &str) -> &str {
    base_url.trim_end_matches('/')
}

/// Returns the Goodbase OAuth `resource` URI (`<origin>/api/v1`).
pub fn api_resource_url(server_origin: &str) -> String {
    format!("{}/api/v1", normalize_base_url(server_origin))
}

/// Validates and normalizes a Goodbase server address, requiring `https:`.
///
/// Accepts either a bare host (`studio.example.com`) or a full `https://` origin.
/// Rejects plaintext `http://`, userinfo, query strings, fragments, non-root paths,
/// whitespace, and invalid hostnames.
pub fn validate_server_url(input: &str) -> Result<ValidatedServer, AuthError> {
    validate_server_url_inner(input, false)
}

/// Validates and normalizes a Goodbase server address, additionally permitting
/// plaintext `http://localhost[:<port>]`, `http://127.0.0.1[:<port>]`, and
/// `http://[::1][:<port>]` for local development.
pub fn validate_server_url_allowing_localhost(input: &str) -> Result<ValidatedServer, AuthError> {
    validate_server_url_inner(input, true)
}

fn validate_server_url_inner(
    input: &str,
    allow_localhost_http: bool,
) -> Result<ValidatedServer, AuthError> {
    if input.is_empty() {
        return Err(AuthError::InvalidServerUrl(
            "server address must not be empty".to_string(),
        ));
    }

    if input.chars().any(|c| c.is_whitespace() || c.is_control()) {
        return Err(AuthError::InvalidServerUrl(
            "server address must not contain whitespace or control characters".to_string(),
        ));
    }

    if input.contains('\\') {
        return Err(AuthError::InvalidServerUrl(
            "server address must not contain backslashes".to_string(),
        ));
    }

    let candidate = if input.contains("://") {
        input.to_string()
    } else {
        if input.starts_with('/') {
            return Err(AuthError::InvalidServerUrl(
                "server address must not start with '/'".to_string(),
            ));
        }
        format!("https://{input}")
    };

    if authority_contains_at(&candidate) {
        return Err(AuthError::InvalidServerUrl(
            "server address must not include userinfo".to_string(),
        ));
    }

    let parsed = Url::parse(&candidate)
        .map_err(|err| AuthError::InvalidServerUrl(format!("malformed URL: {err}")))?;

    if !parsed.username().is_empty() || parsed.password().is_some() {
        return Err(AuthError::InvalidServerUrl(
            "server address must not include userinfo".to_string(),
        ));
    }

    if parsed.query().is_some() {
        return Err(AuthError::InvalidServerUrl(
            "server address must not include a query string".to_string(),
        ));
    }

    if parsed.fragment().is_some() {
        return Err(AuthError::InvalidServerUrl(
            "server address must not include a fragment".to_string(),
        ));
    }

    if parsed.path() != "/" && !parsed.path().is_empty() {
        return Err(AuthError::InvalidServerUrl(
            "server address must not include a path".to_string(),
        ));
    }

    if parsed.port() == Some(0) {
        return Err(AuthError::InvalidServerUrl(
            "server port must not be 0".to_string(),
        ));
    }

    let host = parsed.host().ok_or_else(|| {
        AuthError::InvalidServerUrl("server address is missing a host".to_string())
    })?;

    validate_host(&host)?;

    match parsed.scheme() {
        "https" => {}
        "http" if allow_localhost_http && is_loopback_host(&host) => {}
        "http" => {
            return Err(AuthError::InvalidServerUrl(
                "server address must use https".to_string(),
            ));
        }
        scheme => {
            return Err(AuthError::InvalidServerUrl(format!(
                "unsupported URL scheme '{scheme}'"
            )));
        }
    }

    let host_str = match host {
        Host::Domain(domain) => domain.to_string(),
        Host::Ipv4(ip) => ip.to_string(),
        Host::Ipv6(ip) => format!("[{ip}]"),
    };

    let origin = match parsed.port() {
        Some(port) => format!("{}://{host_str}:{port}", parsed.scheme()),
        None => format!("{}://{host_str}", parsed.scheme()),
    };

    Ok(ValidatedServer { origin })
}

fn authority_contains_at(url_with_scheme: &str) -> bool {
    let Some((_, rest)) = url_with_scheme.split_once("://") else {
        return false;
    };
    let authority_end = rest.find(['/', '?', '#']).unwrap_or(rest.len());
    rest[..authority_end].contains('@')
}

fn is_loopback_host(host: &Host<&str>) -> bool {
    match host {
        Host::Domain(domain) => domain.eq_ignore_ascii_case("localhost"),
        Host::Ipv4(ip) => ip.is_loopback(),
        Host::Ipv6(ip) => ip.is_loopback(),
    }
}

fn validate_host(host: &Host<&str>) -> Result<(), AuthError> {
    match host {
        Host::Ipv4(_) | Host::Ipv6(_) => Ok(()),
        Host::Domain(domain) => validate_domain(domain),
    }
}

fn validate_domain(domain: &str) -> Result<(), AuthError> {
    if domain.is_empty() || domain.len() > 253 {
        return Err(AuthError::InvalidServerUrl(
            "invalid hostname length".to_string(),
        ));
    }

    if domain.starts_with('.') || domain.ends_with('.') || domain.contains("..") {
        return Err(AuthError::InvalidServerUrl(
            "hostname contains empty label".to_string(),
        ));
    }

    let labels: Vec<&str> = domain.split('.').collect();
    if labels.len() == 1 && !domain.eq_ignore_ascii_case("localhost") {
        return Err(AuthError::InvalidServerUrl(
            "hostname must be a fully qualified domain name".to_string(),
        ));
    }

    for label in labels {
        if label.is_empty() || label.len() > 63 {
            return Err(AuthError::InvalidServerUrl(
                "hostname label has invalid length".to_string(),
            ));
        }
        let bytes = label.as_bytes();
        if !bytes[0].is_ascii_alphanumeric() || !bytes[bytes.len() - 1].is_ascii_alphanumeric() {
            return Err(AuthError::InvalidServerUrl(
                "hostname label must start and end with an ASCII letter or digit".to_string(),
            ));
        }
        if !bytes
            .iter()
            .all(|byte| byte.is_ascii_alphanumeric() || *byte == b'-')
        {
            return Err(AuthError::InvalidServerUrl(
                "hostname label contains invalid characters".to_string(),
            ));
        }
    }

    Ok(())
}

/// Resolves the initial server origin from the application's [`ServerPolicy`]
/// and any previously saved user server preference.
pub fn resolve_initial_server(
    policy: &ServerPolicy,
    saved_server: Option<&str>,
) -> Option<ValidatedServer> {
    resolve_initial_server_with(policy, saved_server, validate_server_url)
}

/// Variant of [`resolve_initial_server`] for local development that also permits
/// `http://localhost:<port>` and `http://127.0.0.1:<port>`.
pub fn resolve_initial_server_allowing_localhost(
    policy: &ServerPolicy,
    saved_server: Option<&str>,
) -> Option<ValidatedServer> {
    resolve_initial_server_with(policy, saved_server, validate_server_url_allowing_localhost)
}

fn resolve_initial_server_with<F>(
    policy: &ServerPolicy,
    saved_server: Option<&str>,
    validate: F,
) -> Option<ValidatedServer>
where
    F: Fn(&str) -> Result<ValidatedServer, AuthError>,
{
    match policy {
        ServerPolicy::Fixed(url) => validate(url).ok(),
        ServerPolicy::Configurable { default } => saved_server
            .and_then(|saved| validate(saved).ok())
            .or_else(|| validate(default).ok()),
        ServerPolicy::AskOnLaunch => saved_server.and_then(|saved| validate(saved).ok()),
    }
}

/// RFC 7636 PKCE verifier and S256 challenge pair.
#[derive(Clone, PartialEq, Eq)]
pub struct PkcePair {
    pub verifier: String,
    pub challenge: String,
}

impl fmt::Debug for PkcePair {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("PkcePair")
            .field("verifier", &"<redacted>")
            .field("challenge", &self.challenge)
            .finish()
    }
}

impl PkcePair {
    /// Generates a fresh 32-byte base64url verifier and its S256 challenge.
    pub fn generate() -> Self {
        let mut bytes = [0u8; 32];
        OsRng.fill_bytes(&mut bytes);
        Self::from_verifier_bytes(&bytes)
    }

    /// Encodes raw verifier bytes as base64url (no padding) and derives the S256 challenge.
    pub fn from_verifier_bytes(bytes: &[u8]) -> Self {
        let verifier = URL_SAFE_NO_PAD.encode(bytes);
        Self::from_verifier(verifier)
    }

    /// Derives an S256 challenge from an existing PKCE code verifier string.
    pub fn from_verifier(verifier: impl Into<String>) -> Self {
        let verifier = verifier.into();
        let challenge = pkce_s256_challenge(&verifier);
        Self {
            verifier,
            challenge,
        }
    }
}

/// Computes the RFC 7636 `S256` challenge (`BASE64URL(SHA256(ASCII(verifier)))`).
pub fn pkce_s256_challenge(verifier: &str) -> String {
    let digest = Sha256::digest(verifier.as_bytes());
    URL_SAFE_NO_PAD.encode(digest)
}

/// Generates an opaque 24-byte base64url CSRF `state` token.
pub fn generate_state() -> String {
    let mut bytes = [0u8; 24];
    OsRng.fill_bytes(&mut bytes);
    URL_SAFE_NO_PAD.encode(bytes)
}

/// Parameters for constructing a Goodbase OAuth 2.1 authorization URL.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AuthorizeUrlParams<'a> {
    pub server_origin: &'a str,
    pub client_id: &'a str,
    pub redirect_uri: &'a str,
    pub scope: &'a str,
    pub state: &'a str,
    pub code_challenge: &'a str,
    /// Optional explicit RFC 8707 `resource` parameter. Defaults to `<origin>/api/v1`.
    pub resource: Option<&'a str>,
}

/// Builds the `<origin>/oauth/authorize` URL bound to `<origin>/api/v1`.
pub fn build_authorize_url(params: &AuthorizeUrlParams<'_>) -> Result<String, AuthError> {
    let base = normalize_base_url(params.server_origin);
    let mut url = Url::parse(&format!("{base}/oauth/authorize"))
        .map_err(|err| AuthError::InvalidServerUrl(format!("malformed authorize URL: {err}")))?;

    let default_resource = api_resource_url(base);
    let resource = params.resource.unwrap_or(&default_resource);

    url.query_pairs_mut()
        .append_pair("response_type", "code")
        .append_pair("client_id", params.client_id)
        .append_pair("redirect_uri", params.redirect_uri)
        .append_pair("scope", params.scope)
        .append_pair("state", params.state)
        .append_pair("code_challenge", params.code_challenge)
        .append_pair("code_challenge_method", "S256")
        .append_pair("resource", resource);

    Ok(url.into())
}

/// Validated authorization code returned from [`LoopbackCallbackServer`].
#[derive(Clone, PartialEq, Eq)]
pub struct AuthorizationCallback {
    pub code: String,
    pub state: String,
}

impl fmt::Debug for AuthorizationCallback {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("AuthorizationCallback")
            .field("code", &"<redacted>")
            .field("state", &self.state)
            .finish()
    }
}

/// Ephemeral localhost HTTP listener (`127.0.0.1:0`) that receives the OAuth 2.1
/// browser redirect at `/callback`, validates `state`, and replies with a clean HTML page.
pub struct LoopbackCallbackServer {
    listener: TcpListener,
    port: u16,
}

impl LoopbackCallbackServer {
    /// Binds an ephemeral port on `127.0.0.1`.
    pub async fn bind() -> Result<Self, AuthError> {
        let std_listener = std::net::TcpListener::bind((Ipv4Addr::LOCALHOST, 0))
            .map_err(|err| AuthError::LoopbackIo(err.to_string()))?;
        std_listener
            .set_nonblocking(true)
            .map_err(|err| AuthError::LoopbackIo(err.to_string()))?;
        let listener = {
            let _guard = crate::shared_tokio_handle().enter();
            TcpListener::from_std(std_listener)
        }
        .map_err(|err| AuthError::LoopbackIo(err.to_string()))?;
        let port = listener
            .local_addr()
            .map_err(|err| AuthError::LoopbackIo(err.to_string()))?
            .port();
        Ok(Self { listener, port })
    }

    /// Returns the ephemeral TCP port allocated by the OS.
    pub fn port(&self) -> u16 {
        self.port
    }

    /// Returns the loopback redirect URI (`http://127.0.0.1:<port>/callback`).
    pub fn redirect_uri(&self) -> String {
        format!("http://127.0.0.1:{}/callback", self.port)
    }

    /// Waits for a single OAuth callback matching `expected_state` and RFC 9207 `expected_issuer`,
    /// bounded by `timeout` and cancellable via `cancel` (triggered when the watch value becomes
    /// `true`).
    ///
    /// Unrelated browser requests such as `/favicon.ico` and `/callback` requests with a missing or
    /// mismatched `state` receive a 4xx response and do not abort waiting for the legitimate
    /// callback. Consumes the listener so the socket closes cleanly as soon as the callback
    /// finishes, times out, or is cancelled.
    pub async fn wait_for_callback(
        self,
        expected_state: &str,
        expected_issuer: &str,
        timeout: Duration,
        cancel: watch::Receiver<bool>,
    ) -> Result<AuthorizationCallback, AuthError> {
        struct AbortOnDrop<T>(tokio::task::JoinHandle<T>);

        impl<T> Drop for AbortOnDrop<T> {
            fn drop(&mut self) {
                self.0.abort();
            }
        }

        let expected_state = expected_state.to_string();
        let expected_issuer = expected_issuer.to_string();
        let mut handle = AbortOnDrop(crate::shared_tokio_handle().spawn(async move {
            self.run_callback_loop(&expected_state, &expected_issuer, timeout, cancel)
                .await
        }));
        (&mut handle.0)
            .await
            .map_err(|err| AuthError::LoopbackIo(format!("loopback callback task failed: {err}")))?
    }

    async fn run_callback_loop(
        self,
        expected_state: &str,
        expected_issuer: &str,
        timeout: Duration,
        mut cancel: watch::Receiver<bool>,
    ) -> Result<AuthorizationCallback, AuthError> {
        let deadline = Instant::now() + timeout;
        let normalized_expected_issuer = normalize_base_url(expected_issuer);

        loop {
            let stream = tokio::select! {
                biased;
                () = wait_for_cancel(&mut cancel) => {
                    return Err(AuthError::Cancelled);
                }
                () = tokio::time::sleep_until(deadline) => {
                    return Err(AuthError::TimedOut);
                }
                accepted = self.listener.accept() => {
                    let (stream, _) = accepted
                        .map_err(|err| AuthError::LoopbackIo(err.to_string()))?;
                    stream
                }
            };

            let raw_head = tokio::select! {
                biased;
                () = wait_for_cancel(&mut cancel) => {
                    return Err(AuthError::Cancelled);
                }
                () = tokio::time::sleep_until(deadline) => {
                    return Err(AuthError::TimedOut);
                }
                read_result = read_http_head(&stream) => {
                    read_result?
                }
            };

            if raw_head.is_empty() {
                continue;
            }

            let Some((method, target)) = parse_request_line(&raw_head) else {
                let _ = write_http_response(&stream, 400, "Bad Request", ERROR_CALLBACK_HTML).await;
                continue;
            };

            if method != "GET" {
                let _ =
                    write_http_response(&stream, 405, "Method Not Allowed", ERROR_CALLBACK_HTML)
                        .await;
                continue;
            }

            if !target.starts_with('/') {
                let _ = write_http_response(&stream, 400, "Bad Request", ERROR_CALLBACK_HTML).await;
                continue;
            }

            let Ok(url) = Url::parse(&format!("http://127.0.0.1{target}")) else {
                let _ = write_http_response(&stream, 400, "Bad Request", ERROR_CALLBACK_HTML).await;
                continue;
            };

            if url.path() != "/callback" {
                let _ = write_http_response(&stream, 404, "Not Found", ERROR_CALLBACK_HTML).await;
                continue;
            }

            let mut code: Option<String> = None;
            let mut state: Option<String> = None;
            let mut iss: Option<String> = None;
            let mut error: Option<String> = None;
            let mut error_description: Option<String> = None;

            for (key, value) in url.query_pairs() {
                match key.as_ref() {
                    "code" => code = Some(value.into_owned()),
                    "state" => state = Some(value.into_owned()),
                    "iss" => iss = Some(value.into_owned()),
                    "error" => error = Some(value.into_owned()),
                    "error_description" => error_description = Some(value.into_owned()),
                    _ => {}
                }
            }

            let Some(received_state) = state.filter(|value| !value.is_empty()) else {
                let _ = write_http_response(&stream, 400, "Bad Request", ERROR_CALLBACK_HTML).await;
                continue;
            };

            if !constant_time_eq(received_state.as_bytes(), expected_state.as_bytes()) {
                let _ = write_http_response(&stream, 400, "Bad Request", ERROR_CALLBACK_HTML).await;
                continue;
            }

            let Some(received_iss) = iss.filter(|value| !value.is_empty()) else {
                let _ = write_http_response(&stream, 400, "Bad Request", ERROR_CALLBACK_HTML).await;
                return Err(AuthError::MissingIssuer);
            };

            let normalized_received_iss = normalize_base_url(&received_iss);
            if normalized_expected_issuer.is_empty()
                || normalized_received_iss != normalized_expected_issuer
            {
                let _ = write_http_response(&stream, 400, "Bad Request", ERROR_CALLBACK_HTML).await;
                return Err(AuthError::IssuerMismatch {
                    expected: normalized_expected_issuer.to_string(),
                    actual: normalized_received_iss.to_string(),
                });
            }

            if let Some(error) = error {
                let _ = write_http_response(&stream, 400, "Bad Request", ERROR_CALLBACK_HTML).await;
                return Err(AuthError::OAuthCallback {
                    error,
                    description: error_description,
                });
            }

            let Some(received_code) = code.filter(|value| !value.is_empty()) else {
                let _ = write_http_response(&stream, 400, "Bad Request", ERROR_CALLBACK_HTML).await;
                return Err(AuthError::MissingAuthorizationCode);
            };

            let _ = write_http_response(&stream, 200, "OK", SUCCESS_CALLBACK_HTML).await;
            return Ok(AuthorizationCallback {
                code: received_code,
                state: received_state,
            });
        }
    }
}

async fn wait_for_cancel(cancel: &mut watch::Receiver<bool>) {
    if *cancel.borrow() {
        return;
    }
    while cancel.changed().await.is_ok() {
        if *cancel.borrow() {
            return;
        }
    }
    std::future::pending::<()>().await;
}

async fn read_http_head(stream: &TcpStream) -> Result<Vec<u8>, AuthError> {
    let mut data = Vec::with_capacity(1024);
    let mut chunk = [0u8; 1024];

    loop {
        stream
            .readable()
            .await
            .map_err(|err| AuthError::LoopbackIo(err.to_string()))?;

        match stream.try_read(&mut chunk) {
            Ok(0) => break,
            Ok(n) => {
                let remaining = MAX_CALLBACK_REQUEST_BYTES.saturating_sub(data.len());
                let to_copy = n.min(remaining);
                data.extend_from_slice(&chunk[..to_copy]);
                if data.windows(4).any(|w| w == b"\r\n\r\n")
                    || data.windows(2).any(|w| w == b"\n\n")
                    || data.len() >= MAX_CALLBACK_REQUEST_BYTES
                {
                    break;
                }
            }
            Err(err) if err.kind() == io::ErrorKind::WouldBlock => continue,
            Err(err) => return Err(AuthError::LoopbackIo(err.to_string())),
        }
    }

    Ok(data)
}

async fn write_http_response(
    stream: &TcpStream,
    status: u16,
    reason: &str,
    body: &str,
) -> Result<(), AuthError> {
    let response = format!(
        "HTTP/1.1 {status} {reason}\r\n\
         Content-Type: text/html; charset=utf-8\r\n\
         Cache-Control: no-store\r\n\
         Connection: close\r\n\
         Content-Length: {}\r\n\
         \r\n\
         {body}",
        body.len()
    );
    write_all_http(stream, response.as_bytes()).await
}

async fn write_all_http(stream: &TcpStream, bytes: &[u8]) -> Result<(), AuthError> {
    let mut written = 0;
    while written < bytes.len() {
        stream
            .writable()
            .await
            .map_err(|err| AuthError::LoopbackIo(err.to_string()))?;

        match stream.try_write(&bytes[written..]) {
            Ok(0) => {
                return Err(AuthError::LoopbackIo(
                    "loopback peer closed connection while writing response".to_string(),
                ));
            }
            Ok(n) => written += n,
            Err(err) if err.kind() == io::ErrorKind::WouldBlock => continue,
            Err(err) => return Err(AuthError::LoopbackIo(err.to_string())),
        }
    }
    Ok(())
}

fn parse_request_line(head: &[u8]) -> Option<(&str, &str)> {
    let text = std::str::from_utf8(head).ok()?;
    let line = text.lines().next()?;
    let mut parts = line.split_whitespace();
    let method = parts.next()?;
    let target = parts.next()?;
    let _version = parts.next()?;
    Some((method, target))
}

fn constant_time_eq(left: &[u8], right: &[u8]) -> bool {
    if left.len() != right.len() {
        return false;
    }
    let mut diff = 0u8;
    for (&a, &b) in left.iter().zip(right.iter()) {
        diff |= a ^ b;
    }
    diff == 0
}

/// Request parameters for exchanging an OAuth 2.1 authorization code + PKCE verifier.
#[derive(Clone, PartialEq, Eq)]
pub struct ExchangeCodeRequest<'a> {
    pub server_origin: &'a str,
    pub client_id: &'a str,
    pub redirect_uri: &'a str,
    pub code: &'a str,
    pub code_verifier: &'a str,
    /// Optional explicit RFC 8707 `resource` parameter. Defaults to `<origin>/api/v1`.
    pub resource: Option<&'a str>,
}

impl fmt::Debug for ExchangeCodeRequest<'_> {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("ExchangeCodeRequest")
            .field("server_origin", &self.server_origin)
            .field("client_id", &self.client_id)
            .field("redirect_uri", &self.redirect_uri)
            .field("code", &"<redacted>")
            .field("code_verifier", &"<redacted>")
            .field("resource", &self.resource)
            .finish()
    }
}

/// Request parameters for rotating an OAuth 2.1 refresh token.
#[derive(Clone, PartialEq, Eq)]
pub struct RefreshTokensRequest<'a> {
    pub server_origin: &'a str,
    pub client_id: &'a str,
    pub refresh_token: &'a str,
    /// Optional explicit RFC 8707 `resource` parameter. Defaults to `<origin>/api/v1`.
    pub resource: Option<&'a str>,
}

impl fmt::Debug for RefreshTokensRequest<'_> {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("RefreshTokensRequest")
            .field("server_origin", &self.server_origin)
            .field("client_id", &self.client_id)
            .field("refresh_token", &"<redacted>")
            .field("resource", &self.resource)
            .finish()
    }
}

/// Token type hint for RFC 7009 revocation requests.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TokenTypeHint {
    AccessToken,
    RefreshToken,
}

impl TokenTypeHint {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::AccessToken => "access_token",
            Self::RefreshToken => "refresh_token",
        }
    }
}

/// Request parameters for revoking an access or refresh token via `POST /oauth/revoke`.
#[derive(Clone, PartialEq, Eq)]
pub struct RevokeTokenRequest<'a> {
    pub client_id: &'a str,
    pub token: &'a str,
    pub token_type_hint: Option<TokenTypeHint>,
}

impl fmt::Debug for RevokeTokenRequest<'_> {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("RevokeTokenRequest")
            .field("client_id", &self.client_id)
            .field("token", &"<redacted>")
            .field("token_type_hint", &self.token_type_hint)
            .finish()
    }
}

#[derive(Deserialize)]
struct RawTokenResponse {
    access_token: Option<String>,
    refresh_token: Option<String>,
    expires_in: Option<u64>,
    expires_at: Option<String>,
}

#[derive(Deserialize)]
struct RawOAuthErrorResponse {
    error: Option<String>,
    error_description: Option<String>,
    detail: Option<String>,
}

/// Exchanges an authorization code + PKCE verifier via `POST /oauth/token`.
pub async fn exchange_authorization_code(
    transport: &dyn Transport,
    request: &ExchangeCodeRequest<'_>,
) -> Result<SessionTokens, AuthError> {
    let default_resource = api_resource_url(request.server_origin);
    let resource = request.resource.unwrap_or(&default_resource);

    let form_body = form_urlencoded::Serializer::new(String::new())
        .append_pair("grant_type", "authorization_code")
        .append_pair("client_id", request.client_id)
        .append_pair("redirect_uri", request.redirect_uri)
        .append_pair("code", request.code)
        .append_pair("code_verifier", request.code_verifier)
        .append_pair("resource", resource)
        .finish();

    let response = post_form(transport, "/oauth/token", form_body).await?;
    parse_token_response(&response, None)
}

/// Rotates a refresh token into a fresh [`SessionTokens`] pair via `POST /oauth/token`.
pub async fn refresh_session_tokens(
    transport: &dyn Transport,
    request: &RefreshTokensRequest<'_>,
) -> Result<SessionTokens, AuthError> {
    let default_resource = api_resource_url(request.server_origin);
    let resource = request.resource.unwrap_or(&default_resource);

    let form_body = form_urlencoded::Serializer::new(String::new())
        .append_pair("grant_type", "refresh_token")
        .append_pair("client_id", request.client_id)
        .append_pair("refresh_token", request.refresh_token)
        .append_pair("resource", resource)
        .finish();

    let response = post_form(transport, "/oauth/token", form_body).await?;
    parse_token_response(&response, Some(request.refresh_token))
}

/// Revokes an access or refresh token via `POST /oauth/revoke` (RFC 7009).
pub async fn revoke_token(
    transport: &dyn Transport,
    request: &RevokeTokenRequest<'_>,
) -> Result<(), AuthError> {
    let mut serializer = form_urlencoded::Serializer::new(String::new());
    serializer
        .append_pair("client_id", request.client_id)
        .append_pair("token", request.token);
    if let Some(hint) = request.token_type_hint {
        serializer.append_pair("token_type_hint", hint.as_str());
    }
    let form_body = serializer.finish();

    let response = post_form(transport, "/oauth/revoke", form_body).await?;
    if (200..300).contains(&response.status) {
        return Ok(());
    }
    Err(AuthError::Api(parse_oauth_http_error(&response)))
}

async fn post_form(
    transport: &dyn Transport,
    path: &str,
    form_body: String,
) -> Result<HttpResponse, AuthError> {
    let http_request = HttpRequest {
        method: HttpMethod::Post,
        path: path.to_string(),
        headers: vec![
            (
                "content-type".to_string(),
                "application/x-www-form-urlencoded".to_string(),
            ),
            ("accept".to_string(), "application/json".to_string()),
        ],
        body: Some(form_body.into_bytes()),
    };

    transport.send(http_request).await.map_err(AuthError::Api)
}

fn parse_token_response(
    response: &HttpResponse,
    fallback_refresh_token: Option<&str>,
) -> Result<SessionTokens, AuthError> {
    if !(200..300).contains(&response.status) {
        return Err(AuthError::Api(parse_oauth_http_error(response)));
    }

    let payload: RawTokenResponse = serde_json::from_slice(&response.body).map_err(|_| {
        AuthError::MalformedTokenResponse("authorization server returned invalid JSON".to_string())
    })?;

    let access_token = payload
        .access_token
        .filter(|token| !token.is_empty())
        .ok_or_else(|| {
            AuthError::MalformedTokenResponse("missing access_token in token response".to_string())
        })?;

    let refresh_token = payload
        .refresh_token
        .filter(|token| !token.is_empty())
        .or_else(|| fallback_refresh_token.map(str::to_string));

    let expires_at = payload
        .expires_at
        .filter(|ts| !ts.is_empty())
        .or_else(|| payload.expires_in.map(expires_at_rfc3339_from_now));

    Ok(SessionTokens {
        access_token,
        refresh_token,
        expires_at,
    })
}

fn parse_oauth_http_error(response: &HttpResponse) -> ApiError {
    let detail = serde_json::from_slice::<RawOAuthErrorResponse>(&response.body)
        .ok()
        .and_then(
            |payload| match (payload.error, payload.error_description, payload.detail) {
                (Some(err), Some(desc), _) => Some(format!("{err}: {desc}")),
                (Some(err), None, _) => Some(err),
                (None, _, Some(detail)) => Some(detail),
                _ => None,
            },
        )
        .unwrap_or_else(|| format!("OAuth request failed with status {}", response.status));

    match response.status {
        401 => ApiError::Unauthorized,
        403 => ApiError::Forbidden(detail),
        404 => ApiError::NotFound(detail),
        422 => ApiError::Validation(detail),
        status => ApiError::Http { status, detail },
    }
}

fn expires_at_rfc3339_from_now(expires_in_secs: u64) -> String {
    let now_secs = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs();
    format_unix_secs_rfc3339(now_secs.saturating_add(expires_in_secs))
}

fn format_unix_secs_rfc3339(unix_secs: u64) -> String {
    let days = (unix_secs / 86_400) as i64;
    let secs_of_day = unix_secs % 86_400;
    let hour = secs_of_day / 3_600;
    let minute = (secs_of_day % 3_600) / 60;
    let second = secs_of_day % 60;

    // Howard Hinnant's civil-from-days algorithm (UTC, proleptic Gregorian calendar).
    let z = days + 719_468;
    let era = if z >= 0 { z } else { z - 146_096 } / 146_097;
    let doe = (z - era * 146_097) as u64;
    let yoe = (doe - doe / 1_460 + doe / 36_524 - doe / 146_096) / 365;
    let y = yoe as i64 + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let day = doy - (153 * mp + 2) / 5 + 1;
    let month = if mp < 10 { mp + 3 } else { mp - 9 };
    let year = y + i64::from(month <= 2);

    format!("{year:04}-{month:02}-{day:02}T{hour:02}:{minute:02}:{second:02}Z")
}

/// Opens an `http://` or `https://` authorization URL in the OS default browser.
pub fn open_system_browser(url: &str) -> Result<(), AuthError> {
    let parsed = Url::parse(url)
        .map_err(|err| AuthError::BrowserLaunch(format!("invalid browser URL: {err}")))?;
    match parsed.scheme() {
        "http" | "https" => {}
        scheme => {
            return Err(AuthError::BrowserLaunch(format!(
                "refusing to open non-HTTP(S) URL scheme '{scheme}'"
            )));
        }
    }
    open::that(url).map_err(|err| AuthError::BrowserLaunch(err.to_string()))
}

/// Abstract credential store implemented by [`OsKeychainStore`] in production
/// and [`MemoryCredentialStore`] in tests.
pub trait CredentialStore: Send + Sync {
    fn load(&self, server_origin: &str) -> Result<Option<SessionTokens>, String>;
    fn save(&self, server_origin: &str, tokens: &SessionTokens) -> Result<(), String>;
    fn clear(&self, server_origin: &str) -> Result<(), String>;
}

fn normalize_credential_key(server_origin: &str) -> String {
    validate_server_url_allowing_localhost(server_origin)
        .map(|validated| validated.origin)
        .unwrap_or_else(|_| normalize_base_url(server_origin.trim()).to_string())
}

/// OS keychain-backed credential store using `keyring` v4 (`v1` API).
///
/// Stores serialized [`SessionTokens`] per normalized server origin under a
/// configurable service name (defaulting to [`DEFAULT_KEYCHAIN_SERVICE`]).
#[derive(Debug, Clone)]
pub struct OsKeychainStore {
    service: String,
}

impl Default for OsKeychainStore {
    fn default() -> Self {
        Self::new(DEFAULT_KEYCHAIN_SERVICE)
    }
}

impl OsKeychainStore {
    pub fn new(service: impl Into<String>) -> Self {
        Self {
            service: service.into(),
        }
    }

    pub fn service(&self) -> &str {
        &self.service
    }
}

impl CredentialStore for OsKeychainStore {
    fn load(&self, server_origin: &str) -> Result<Option<SessionTokens>, String> {
        let key = normalize_credential_key(server_origin);
        let entry = keyring::Entry::new(&self.service, &key)
            .map_err(|err| format!("keychain entry error: {err}"))?;

        match entry.get_password() {
            Ok(raw) => serde_json::from_str::<SessionTokens>(&raw)
                .map(Some)
                .map_err(|_| "stored keychain credentials are malformed".to_string()),
            Err(keyring::Error::NoEntry) => Ok(None),
            Err(err) => Err(format!("keychain read failed: {err}")),
        }
    }

    fn save(&self, server_origin: &str, tokens: &SessionTokens) -> Result<(), String> {
        let key = normalize_credential_key(server_origin);
        let serialized = serde_json::to_string(tokens)
            .map_err(|_| "failed to serialize session tokens".to_string())?;
        let entry = keyring::Entry::new(&self.service, &key)
            .map_err(|err| format!("keychain entry error: {err}"))?;

        entry
            .set_password(&serialized)
            .map_err(|err| format!("keychain write failed: {err}"))
    }

    fn clear(&self, server_origin: &str) -> Result<(), String> {
        let key = normalize_credential_key(server_origin);
        let entry = keyring::Entry::new(&self.service, &key)
            .map_err(|err| format!("keychain entry error: {err}"))?;

        match entry.delete_credential() {
            Ok(()) | Err(keyring::Error::NoEntry) => Ok(()),
            Err(err) => Err(format!("keychain delete failed: {err}")),
        }
    }
}

/// In-memory [`CredentialStore`] for headless tests and ephemeral sessions.
#[derive(Clone, Default)]
pub struct MemoryCredentialStore {
    entries: Arc<Mutex<BTreeMap<String, SessionTokens>>>,
}

impl fmt::Debug for MemoryCredentialStore {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let origins: Vec<String> = self
            .entries
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .keys()
            .cloned()
            .collect();
        f.debug_struct("MemoryCredentialStore")
            .field("origins", &origins)
            .finish()
    }
}

impl MemoryCredentialStore {
    pub fn new() -> Self {
        Self::default()
    }
}

impl CredentialStore for MemoryCredentialStore {
    fn load(&self, server_origin: &str) -> Result<Option<SessionTokens>, String> {
        let key = normalize_credential_key(server_origin);
        let guard = self.entries.lock().unwrap_or_else(|e| e.into_inner());
        Ok(guard.get(&key).cloned())
    }

    fn save(&self, server_origin: &str, tokens: &SessionTokens) -> Result<(), String> {
        let key = normalize_credential_key(server_origin);
        let mut guard = self.entries.lock().unwrap_or_else(|e| e.into_inner());
        guard.insert(key, tokens.clone());
        Ok(())
    }

    fn clear(&self, server_origin: &str) -> Result<(), String> {
        let key = normalize_credential_key(server_origin);
        let mut guard = self.entries.lock().unwrap_or_else(|e| e.into_inner());
        guard.remove(&key);
        Ok(())
    }
}
