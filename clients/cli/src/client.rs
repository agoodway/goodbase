//! Shared transport for declarative operations and custom handlers.

use crate::{
    NAME, args::Args, commands::Method, config, oauth, output::Error, request::Request,
    service_client::Refresher,
};
use goodbase_client::{
    ACCOUNT_HEADER, AccountClient, ApiError, BoxFuture, Client as SdkClient, HttpMethod,
    HttpRequest, HttpResponse, StaticTokenProvider, Transport, error::documented_errors_detail,
};
use std::{
    future::Future,
    io::Read,
    sync::Arc,
    task::{Context, Poll, Wake, Waker},
    thread,
    time::Duration,
};
use ureq::http::{HeaderMap, HeaderName, HeaderValue};

pub enum RequestBody {
    Json(Vec<u8>),
    Raw {
        content_type: String,
        bytes: Vec<u8>,
    },
    Multipart(Vec<MultipartPart>),
}

pub struct MultipartPart {
    pub name: String,
    pub filename: Option<String>,
    pub content_type: Option<String>,
    pub bytes: Vec<u8>,
}

impl RequestBody {
    fn encode(self) -> Result<(String, Vec<u8>), Error> {
        match self {
            Self::Json(bytes) => Ok(("application/json".into(), bytes)),
            Self::Raw {
                content_type,
                bytes,
            } => Ok((content_type, bytes)),
            Self::Multipart(parts) => multipart(parts),
        }
    }
}

fn multipart(parts: Vec<MultipartPart>) -> Result<(String, Vec<u8>), Error> {
    let mut boundary = String::from("goodbase-part");
    while parts.iter().any(|p| {
        p.bytes
            .windows(boundary.len())
            .any(|w| w == boundary.as_bytes())
    }) {
        boundary.push('x');
        if boundary.len() > 70 {
            return Err("could not choose multipart boundary".into());
        }
    }
    let mut body = Vec::new();
    for part in parts {
        let quoted = |s: &str| -> Result<String, Error> {
            if s.chars().any(char::is_control) {
                return Err("invalid multipart field".into());
            }
            Ok(s.replace('\\', "\\\\").replace('"', "\\\""))
        };
        let mut headers = format!(
            "--{boundary}\r\nContent-Disposition: form-data; name=\"{}\"",
            quoted(&part.name)?
        );
        if let Some(name) = part.filename {
            headers += &format!("; filename=\"{}\"", quoted(&name)?);
        }
        if let Some(content_type) = part.content_type {
            HeaderValue::from_str(&content_type).map_err(|_| "invalid multipart content type")?;
            headers += &format!("\r\nContent-Type: {content_type}");
        }
        body.extend(headers.as_bytes());
        body.extend(b"\r\n\r\n");
        body.extend(part.bytes);
        body.extend(b"\r\n");
    }
    body.extend(format!("--{boundary}--\r\n").as_bytes());
    Ok((format!("multipart/form-data; boundary={boundary}"), body))
}

pub enum AuthScheme {
    Bearer(String),
    ApiKey { header: String, value: String },
    None,
}

#[derive(Clone, Copy)]
pub enum ResponseMode {
    Json,
    Bytes,
    Stream,
}

pub enum Response {
    Json(Vec<u8>),
    Bytes(Vec<u8>),
    Stream(Box<dyn Read>),
}

pub struct Client {
    agent: ureq::Agent,
    headers: HeaderMap,
}

/// For each OAuth request, whatever `--timeout` says: cutting off a renewal can
/// lose the new refresh token, and others wait on the config lock meanwhile.
pub(crate) const OAUTH_TIMEOUT: Duration = Duration::from_secs(30);

fn agent(timeout: Duration) -> ureq::Agent {
    ureq::Agent::config_builder()
        .http_status_as_error(false)
        .max_redirects(0)
        .max_redirects_will_error(false)
        .timeout_global(Some(timeout))
        .user_agent(format!("{NAME}/{}", env!("CARGO_PKG_VERSION")))
        .build()
        .into()
}

fn custom_header(name: &str, value: &str) -> Result<(HeaderName, HeaderValue), Error> {
    let invalid = "invalid header name or value.";
    let name = HeaderName::from_bytes(name.as_bytes()).map_err(|_| invalid)?;
    if matches!(
        name.as_str(),
        "host" | "content-length" | "transfer-encoding" | "connection"
    ) || name.as_str().eq_ignore_ascii_case(ACCOUNT_HEADER)
    {
        return Err("header is reserved by the HTTP client.".into());
    }
    let mut value = HeaderValue::from_str(value).map_err(|_| invalid)?;
    value.set_sensitive(true);
    Ok((name, value))
}

impl Client {
    pub fn new(args: &Args) -> Result<Self, Error> {
        let (_, timeout) = config::variable("TIMEOUT");
        let seconds = args
            .flag("--timeout")
            .or(timeout.as_deref().filter(|s| !s.is_empty()))
            .unwrap_or("30")
            .parse::<u32>()
            .ok()
            .filter(|s| *s > 0)
            .ok_or("--timeout requires a positive number of seconds.")?;
        let mut headers = HeaderMap::new();
        for raw in args.values("--header") {
            let (name, value) = raw
                .split_once(':')
                .ok_or("--header requires Name: Value.")?;
            let (name, value) = custom_header(name, value.trim_matches([' ', '\t']))?;
            headers.append(name, value);
        }
        let timeout = Duration::from_secs(seconds.into());
        Ok(Self {
            agent: agent(timeout),
            headers,
        })
    }

    pub(crate) fn oauth(&self) -> oauth::Http {
        oauth::Http::new(agent(OAUTH_TIMEOUT), self.headers.clone())
    }

    /// The credential to send to `connection.base_url`: the API key, or an
    /// access token of the OAuth client or the sign-in, which is renewed first
    /// when it has expired.
    pub fn auth(&self, connection: &config::Connection) -> Result<AuthScheme, Error> {
        if let Some(key) = &connection.api_key {
            return Ok(AuthScheme::Bearer(key.clone()));
        }
        if let Some(client) = &connection.service_client {
            let token = client.access_token(&self.oauth(), &connection.base_url, None)?;
            return Ok(AuthScheme::Bearer(token.value));
        }
        if let Some(login) = &connection.login {
            let token = oauth::access_token(&self.oauth(), login, &connection.base_url)?;
            return Ok(AuthScheme::Bearer(token));
        }
        if let Some(reason) = connection.withheld_key() {
            return Err(reason);
        }
        Err(format!(
            "not signed in. Run '{NAME} login', or set an API key with '{NAME} configure --env <name> --url {} --api-key <key>' or {}_API_KEY.",
            connection.base_url,
            config::prefix()
        )
        .into())
    }

    /// A copy that also sends `headers`, such as an operation's declared
    /// `Idempotency-Key`. Each replaces a `--header` of the same name.
    pub fn with_headers(&self, headers: &[(&str, &str)]) -> Result<Self, Error> {
        let mut copy = self.headers.clone();
        for (name, value) in headers {
            let (name, value) = custom_header(name, value)?;
            copy.insert(name, value);
        }
        Ok(Self {
            agent: self.agent.clone(),
            headers: copy,
        })
    }

    /// Declarative JSON requests resolve credentials only when needed.
    pub fn execute(&self, request: &Request, args: &Args) -> Result<Vec<u8>, Error> {
        let connection = if request.requires_api_key {
            config::resolve(args)?
        } else {
            config::resolve_public(args)?
        };
        self.execute_resolved(request, connection)
    }

    pub(crate) fn execute_resolved(
        &self,
        request: &Request,
        connection: config::Connection,
    ) -> Result<Vec<u8>, Error> {
        let client = connection
            .service_client
            .as_ref()
            .filter(|_| request.requires_api_key);
        let mut cached = false;
        let auth = if let Some(client) = client {
            let token = client.access_token(&self.oauth(), &connection.base_url, None)?;
            cached = token.cached;
            AuthScheme::Bearer(token.value)
        } else if request.requires_api_key {
            self.auth(&connection)?
        } else {
            AuthScheme::None
        };
        let account = if request.account_scoped {
            request.account.as_deref().or(connection.account.as_deref())
        } else {
            None
        };
        let address = format!("{}{}", connection.base_url, request.path);
        let send = |auth: &AuthScheme| {
            self.send_inner(
                request.method,
                &address,
                auth,
                request
                    .body
                    .as_deref()
                    .map(|bytes| ("application/json", bytes)),
                ResponseMode::Json,
                account,
            )
        };
        let mut result = send(&auth);
        // A cached token can be revoked before it expires. The server refused
        // the request without acting on it, so it is safe to send again.
        if let (Some(client), true, AuthScheme::Bearer(old), Err(error)) =
            (client, cached, &auth, &result)
            && unauthorized(error)
        {
            let token = client.access_token(&self.oauth(), &connection.base_url, Some(old))?;
            result = send(&AuthScheme::Bearer(token.value));
        }
        let response = result.map_err(|error| match client {
            Some(client) => client.redact(error),
            None if connection.login.is_some()
                && request.requires_api_key
                && unauthorized(&error) =>
            {
                let (Error::Message(text) | Error::Usage(text)) = error;
                format!("{text}\nRun '{NAME} login' to sign in again.").into()
            }
            None => error,
        })?;
        let Response::Json(bytes) = response else {
            unreachable!()
        };
        Ok(bytes)
    }

    /// Send to an absolute URL with explicit authentication. A stream is read
    /// on demand and remains subject to the request timeout.
    pub fn send(
        &self,
        method: Method,
        url: &str,
        auth: &AuthScheme,
        body: Option<RequestBody>,
        mode: ResponseMode,
    ) -> Result<Response, Error> {
        let encoded = body.map(RequestBody::encode).transpose()?;
        self.send_inner(
            method,
            url,
            auth,
            encoded
                .as_ref()
                .map(|(mime, bytes)| (mime.as_str(), bytes.as_slice())),
            mode,
            None,
        )
    }

    fn send_inner(
        &self,
        method: Method,
        address: &str,
        auth: &AuthScheme,
        body: Option<(&str, &[u8])>,
        mode: ResponseMode,
        account: Option<&str>,
    ) -> Result<Response, Error> {
        let redact = |mut message: String| {
            let secret = match auth {
                AuthScheme::Bearer(value) | AuthScheme::ApiKey { value, .. } => {
                    Some(value.as_str())
                }
                AuthScheme::None => None,
            };
            for value in secret
                .into_iter()
                .chain(
                    self.headers
                        .values()
                        .filter_map(|v| std::str::from_utf8(v.as_bytes()).ok()),
                )
                .filter(|v| !v.is_empty())
            {
                message = message.replace(value, "[redacted]");
                if let Some(token) = value.strip_prefix("Bearer ").filter(|t| !t.is_empty()) {
                    message = message.replace(token, "[redacted]");
                }
            }
            Error::from(message)
        };
        let uri: ureq::http::Uri = address.parse().map_err(|_| {
            let path = address.split('?').next().unwrap_or_default();
            redact(format!(
                "the request URL is not valid: {path}. \
                 Percent-encode spaces and special characters in the path and query."
            ))
        })?;
        let origin = format!(
            "{}://{}",
            uri.scheme_str().unwrap_or_default(),
            uri.host().unwrap_or_default()
        );
        let origin = match uri.port_u16() {
            Some(port) => format!("{origin}:{port}"),
            None => origin,
        };
        let mut headers = self.headers.clone();
        let accept = match mode {
            ResponseMode::Json => "application/json",
            ResponseMode::Bytes => "application/octet-stream",
            ResponseMode::Stream => "*/*",
        };
        headers
            .entry("accept")
            .or_insert(HeaderValue::from_static(accept));
        if let Some((mime, _)) = body {
            headers.insert(
                "content-type",
                HeaderValue::from_str(mime).map_err(|_| "invalid content type.")?,
            );
        } else if matches!(mode, ResponseMode::Json) {
            headers
                .entry("content-type")
                .or_insert(HeaderValue::from_static("application/json"));
        }
        match auth {
            AuthScheme::Bearer(key) => {
                let mut value = HeaderValue::from_str(&format!("Bearer {key}")).map_err(
                    |_| "the API key has characters that cannot be sent. Check it for line breaks.",
                )?;
                value.set_sensitive(true);
                headers.insert("authorization", value);
            }
            AuthScheme::ApiKey { header, value } => {
                let (name, value) = custom_header(header, value)?;
                headers.insert(name, value);
            }
            AuthScheme::None => {}
        }
        if let Some(account) = account {
            let header = HeaderName::from_bytes(ACCOUNT_HEADER.as_bytes())
                .expect("ACCOUNT_HEADER is a valid HTTP header name");
            headers.insert(
                header,
                HeaderValue::from_str(account).map_err(
                    |_| "the --account value has characters that cannot be sent in an HTTP header.",
                )?,
            );
        }
        let mut builder = ureq::http::Request::builder()
            .method(method.as_str())
            .uri(uri);
        *builder.headers_mut().ok_or("invalid HTTP request.")? = headers;
        let invalid = |_| Error::from("the request could not be built.");
        let result = match (body, method) {
            (Some((_, bytes)), _) => self.agent.run(builder.body(bytes).map_err(invalid)?),
            (None, Method::Post | Method::Put | Method::Patch) => {
                self.agent.run(builder.body(&b""[..]).map_err(invalid)?)
            }
            _ => self.agent.run(builder.body(()).map_err(invalid)?),
        };
        let mut response =
            result.map_err(|e| redact(format!("request to {origin} failed: {e}")))?;
        let status = response.status().as_u16();
        if (300..400).contains(&status) {
            let location = response
                .headers()
                .get("location")
                .and_then(|v| v.to_str().ok())
                .map(|v| format!(" to {}", v.split('?').next().unwrap_or_default()))
                .unwrap_or_default();
            return Err(redact(format!(
                "{status} redirected{location}. Check the base URL."
            )));
        }
        let success = (200..300).contains(&status);
        if success && matches!(mode, ResponseMode::Stream) {
            return Ok(Response::Stream(Box::new(
                response.into_body().into_reader(),
            )));
        }
        let bytes = response
            .body_mut()
            .with_config()
            .limit(u64::MAX)
            .read_to_vec()
            .map_err(|e| redact(format!("could not read the API response: {e}")))?;
        if !success {
            return Err(redact(failure(status, &bytes)));
        }
        Ok(match mode {
            ResponseMode::Json => Response::Json(bytes),
            ResponseMode::Bytes => Response::Bytes(bytes),
            ResponseMode::Stream => unreachable!(),
        })
    }

    /// Builds a typed [`goodbase_client::Client`] backed by this CLI client's
    /// `ureq` transport (preserving `--timeout`, `--header`, zero-redirect
    /// enforcement, and secret redaction) and the resolved CLI connection.
    pub fn sdk_client(&self, args: &Args) -> Result<SdkClient, Error> {
        self.sdk(config::resolve(args)?)
    }

    /// Builds a typed [`goodbase_client::AccountClient`] for the configured
    /// `--account` (or stored account) backed by this CLI client's transport.
    /// A service account has one account of its own: no account header is sent,
    /// and `account_slug()` is `None`.
    pub fn account_client(&self, args: &Args) -> Result<AccountClient, Error> {
        let connection = config::resolve(args)?;
        if connection.uses_service_account() {
            return Ok(self.sdk(connection)?.for_bound_account());
        }
        let account = connection.require_account()?.to_owned();
        Ok(self.sdk(connection)?.for_account(account))
    }

    fn sdk(&self, connection: config::Connection) -> Result<SdkClient, Error> {
        let transport = CliTransport::new(
            self.agent.clone(),
            self.headers.clone(),
            connection.base_url.clone(),
        );
        // A client without a credential can still call public endpoints.
        let token = if connection.has_credential() {
            match self.auth(&connection)? {
                AuthScheme::Bearer(token) => Some(token),
                _ => None,
            }
        } else {
            None
        };
        let sdk = SdkClient::new(connection.base_url.clone(), Arc::new(transport));
        let Some(token) = token else {
            return Ok(sdk);
        };
        let current = Arc::new(StaticTokenProvider::new(token));
        let sdk = sdk.with_token_provider(current.clone());
        Ok(match connection.service_client {
            Some(client) => sdk.with_refresher(Arc::new(Refresher {
                client,
                http: self.oauth(),
                base: connection.base_url,
                current,
            })),
            None => sdk,
        })
    }
}

/// Synchronous [`goodbase_client::Transport`] backed by the CLI's `ureq` agent.
///
/// Shares the CLI's timeout, custom `--header` values, zero-redirect policy,
/// and secret redaction while exposing the full typed `goodbase-client` and
/// `app-client` APIs to CLI commands.
pub struct CliTransport {
    agent: ureq::Agent,
    headers: HeaderMap,
    base_url: String,
}

impl CliTransport {
    pub fn new(agent: ureq::Agent, headers: HeaderMap, base_url: impl Into<String>) -> Self {
        Self {
            agent,
            headers,
            base_url: base_url.into().trim_end_matches('/').to_string(),
        }
    }

    fn resolve_url(&self, path: &str) -> String {
        if path.starts_with("http://") || path.starts_with("https://") {
            path.to_string()
        } else if path.starts_with('/') {
            format!("{}{}", self.base_url, path)
        } else {
            format!("{}/{}", self.base_url, path)
        }
    }

    fn redact(&self, mut message: String, req_headers: &[(String, String)]) -> String {
        for value in self
            .headers
            .values()
            .filter_map(|v| std::str::from_utf8(v.as_bytes()).ok())
            .chain(req_headers.iter().filter_map(|(k, v)| {
                (k.eq_ignore_ascii_case("authorization")
                    || k.eq_ignore_ascii_case("x-api-key")
                    || k.to_ascii_lowercase().contains("token"))
                .then_some(v.as_str())
            }))
            .filter(|v| !v.is_empty())
        {
            message = message.replace(value, "[redacted]");
            if let Some(token) = value.strip_prefix("Bearer ").filter(|t| !t.is_empty()) {
                message = message.replace(token, "[redacted]");
            }
        }
        message
    }

    fn send_sync(&self, request: HttpRequest) -> Result<HttpResponse, ApiError> {
        let address = self.resolve_url(&request.path);
        let uri: ureq::http::Uri = address.parse().map_err(|_| {
            let path = address.split('?').next().unwrap_or_default();
            ApiError::InvalidConfig(self.redact(
                format!(
                    "the request URL is not valid: {path}. \
                     Percent-encode spaces and special characters in the path and query."
                ),
                &request.headers,
            ))
        })?;
        let origin = format!(
            "{}://{}",
            uri.scheme_str().unwrap_or_default(),
            uri.host().unwrap_or_default()
        );
        let origin = match uri.port_u16() {
            Some(port) => format!("{origin}:{port}"),
            None => origin,
        };

        let mut headers = self.headers.clone();
        for (name, value) in &request.headers {
            let header_name = HeaderName::from_bytes(name.as_bytes()).map_err(|_| {
                ApiError::InvalidConfig(format!("invalid HTTP header name: {name}"))
            })?;
            let mut header_value = HeaderValue::from_str(value).map_err(|_| {
                ApiError::InvalidConfig(format!("invalid HTTP header value for {name}"))
            })?;
            if header_name.as_str().eq_ignore_ascii_case("authorization") {
                header_value.set_sensitive(true);
            }
            headers.insert(header_name, header_value);
        }
        headers
            .entry("accept")
            .or_insert(HeaderValue::from_static("application/json"));

        let mut builder = ureq::http::Request::builder()
            .method(request.method.as_str())
            .uri(uri);
        *builder
            .headers_mut()
            .ok_or_else(|| ApiError::InvalidConfig("invalid HTTP request.".to_string()))? = headers;

        let invalid = |_| ApiError::InvalidConfig("the request could not be built.".to_string());
        let result = match (request.body.as_deref(), request.method) {
            (Some(bytes), _) => self.agent.run(builder.body(bytes).map_err(invalid)?),
            (None, HttpMethod::Post | HttpMethod::Put | HttpMethod::Patch) => {
                self.agent.run(builder.body(&b""[..]).map_err(invalid)?)
            }
            _ => self.agent.run(builder.body(()).map_err(invalid)?),
        };
        let mut response = result.map_err(|err| {
            ApiError::Transport(self.redact(
                format!("request to {origin} failed: {err}"),
                &request.headers,
            ))
        })?;

        let status = response.status().as_u16();
        if (300..400).contains(&status) {
            let location = response
                .headers()
                .get("location")
                .and_then(|v| v.to_str().ok())
                .map(|v| format!(" to {}", v.split('?').next().unwrap_or_default()))
                .unwrap_or_default();
            return Err(ApiError::Transport(self.redact(
                format!("{status} redirected{location}. Check the base URL."),
                &request.headers,
            )));
        }

        let response_headers = response
            .headers()
            .iter()
            .map(|(name, value)| {
                (
                    name.as_str().to_string(),
                    String::from_utf8_lossy(value.as_bytes()).into_owned(),
                )
            })
            .collect();
        let body = response
            .body_mut()
            .with_config()
            .limit(u64::MAX)
            .read_to_vec()
            .map_err(|err| {
                ApiError::Transport(self.redact(
                    format!("could not read the API response: {err}"),
                    &request.headers,
                ))
            })?;
        let body = if !(200..300).contains(&status) {
            match String::from_utf8(body) {
                Ok(text) => self.redact(text, &request.headers).into_bytes(),
                Err(err) => err.into_bytes(),
            }
        } else {
            body
        };

        Ok(HttpResponse {
            status,
            headers: response_headers,
            body,
        })
    }
}

impl Transport for CliTransport {
    fn send<'a>(&'a self, request: HttpRequest) -> BoxFuture<'a, Result<HttpResponse, ApiError>> {
        let result = self.send_sync(request);
        Box::pin(std::future::ready(result))
    }
}

struct ThreadWaker(thread::Thread);

impl Wake for ThreadWaker {
    fn wake(self: Arc<Self>) {
        self.0.unpark();
    }
}

/// Polls a [`goodbase_client`] future to completion on the current thread
/// without requiring a Tokio runtime.
pub fn block_on<F: Future>(future: F) -> F::Output {
    let mut future = std::pin::pin!(future);
    let waker = Waker::from(Arc::new(ThreadWaker(thread::current())));
    let mut cx = Context::from_waker(&waker);
    loop {
        match future.as_mut().poll(&mut cx) {
            Poll::Ready(output) => return output,
            Poll::Pending => thread::park(),
        }
    }
}

pub fn execute(request: &Request, args: &Args) -> Result<Vec<u8>, Error> {
    Client::new(args)?.execute(request, args)
}

fn unauthorized(error: &Error) -> bool {
    matches!(error, Error::Message(text) if text.split(' ').next() == Some("401"))
}

/// What an error response says: its status, then the API's own explanation
/// when the body has one in a shape the API documents.
fn failure(status: u16, body: &[u8]) -> String {
    match documented_errors_detail(body) {
        Some(detail) => format!("{status} {detail}"),
        None => status.to_string(),
    }
}

#[cfg(test)]
mod tests {
    use super::failure;

    #[test]
    fn failures_show_the_status_and_any_documented_explanation() {
        assert_eq!(
            failure(404, br#"{"errors":{"detail":"Not Found"}}"#),
            "404 Not Found"
        );
        assert_eq!(
            failure(
                422,
                br#"{"errors":{"name":["can't be blank"],"size":["a","b"]}}"#
            ),
            "422 name: can't be blank; size: a, b"
        );
        for body in [
            &b""[..],
            b"<html>",
            b"[]",
            br#"{"errors":"nope"}"#,
            br#"{"errors":{"nested":{"a":["b"]}}}"#,
            br#"{"error":"other shape"}"#,
        ] {
            assert_eq!(failure(500, body), "500");
        }
    }
}
