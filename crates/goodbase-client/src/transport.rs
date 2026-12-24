use std::collections::{HashMap, VecDeque};
use std::future::{Future, ready};
use std::pin::Pin;
#[cfg(feature = "reqwest")]
use std::sync::Arc;
use std::sync::Mutex;
#[cfg(feature = "reqwest")]
use std::time::Duration;

#[cfg(feature = "reqwest")]
use reqwest::header::{HeaderMap, HeaderName, HeaderValue};
#[cfg(feature = "reqwest")]
use tokio::task::JoinHandle;
#[cfg(feature = "reqwest")]
use url::Url;

use crate::error::ApiError;

pub type BoxFuture<'a, T> = Pin<Box<dyn Future<Output = T> + Send + 'a>>;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum HttpMethod {
    Get,
    Post,
    Put,
    Patch,
    Delete,
}

impl HttpMethod {
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Get => "GET",
            Self::Post => "POST",
            Self::Put => "PUT",
            Self::Patch => "PATCH",
            Self::Delete => "DELETE",
        }
    }

    pub const fn as_openapi_key(self) -> &'static str {
        match self {
            Self::Get => "get",
            Self::Post => "post",
            Self::Put => "put",
            Self::Patch => "patch",
            Self::Delete => "delete",
        }
    }

    #[cfg(feature = "reqwest")]
    fn to_reqwest(self) -> reqwest::Method {
        match self {
            Self::Get => reqwest::Method::GET,
            Self::Post => reqwest::Method::POST,
            Self::Put => reqwest::Method::PUT,
            Self::Patch => reqwest::Method::PATCH,
            Self::Delete => reqwest::Method::DELETE,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HttpRequest {
    pub method: HttpMethod,
    pub path: String,
    pub headers: Vec<(String, String)>,
    pub body: Option<Vec<u8>>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HttpResponse {
    pub status: u16,
    pub headers: Vec<(String, String)>,
    pub body: Vec<u8>,
}

impl HttpResponse {
    pub fn json(status: u16, body: serde_json::Value) -> Self {
        let bytes = serde_json::to_vec(&body).expect("serde_json::Value serialization cannot fail");
        Self {
            status,
            headers: vec![("content-type".to_string(), "application/json".to_string())],
            body: bytes,
        }
    }

    pub fn empty(status: u16) -> Self {
        Self {
            status,
            headers: Vec::new(),
            body: Vec::new(),
        }
    }
}

pub trait Transport: Send + Sync {
    fn send<'a>(&'a self, request: HttpRequest) -> BoxFuture<'a, Result<HttpResponse, ApiError>>;
}

#[cfg(feature = "reqwest")]
mod reqwest_impl {
    use super::*;

    /// Wrapper around [`tokio::runtime::Runtime`] that shuts down in the background
    /// on drop so dropping a [`ReqwestTransport`] inside an async Tokio runtime
    /// never panics with "Cannot drop a runtime in a context where blocking is not allowed".
    #[derive(Debug)]
    struct OwnedRuntime(Option<tokio::runtime::Runtime>);

    impl OwnedRuntime {
        fn new() -> Result<Self, ApiError> {
            let runtime = tokio::runtime::Builder::new_multi_thread()
                .worker_threads(1)
                .thread_name("goodbase-http")
                .enable_all()
                .build()
                .map_err(|err| {
                    ApiError::InvalidConfig(format!("failed to initialize HTTP runtime: {err}"))
                })?;
            Ok(Self(Some(runtime)))
        }

        fn handle(&self) -> &tokio::runtime::Handle {
            self.0
                .as_ref()
                .expect("OwnedRuntime is always Some until dropped")
                .handle()
        }
    }

    impl Drop for OwnedRuntime {
        fn drop(&mut self) {
            if let Some(runtime) = self.0.take() {
                runtime.shutdown_background();
            }
        }
    }

    struct AbortOnDrop<T>(Option<JoinHandle<T>>);

    impl<T> AbortOnDrop<T> {
        fn new(handle: JoinHandle<T>) -> Self {
            Self(Some(handle))
        }

        async fn join(mut self) -> Result<T, tokio::task::JoinError> {
            self.0
                .take()
                .expect("AbortOnDrop handle already taken")
                .await
        }
    }

    impl<T> Drop for AbortOnDrop<T> {
        fn drop(&mut self) {
            if let Some(handle) = self.0.take() {
                handle.abort();
            }
        }
    }

    /// Production HTTP [`Transport`] backed by `reqwest` and an owned lightweight
    /// Tokio runtime so `.send(req).await` works cleanly from `smol` (GPUI),
    /// `futures::executor::block_on`, or Tokio executors without ever panicking
    /// with "no tokio reactor running".
    #[derive(Clone, Debug)]
    pub struct ReqwestTransport {
        base_url: Option<String>,
        client: reqwest::Client,
        runtime: Arc<OwnedRuntime>,
    }

    #[derive(Debug, Clone, Copy, PartialEq, Eq)]
    pub(super) enum RedirectDecision {
        Follow,
        Stop,
        Error(&'static str),
    }

    pub(super) fn evaluate_redirect(url: &Url, previous: &[Url]) -> RedirectDecision {
        if previous.len() >= 5 {
            return RedirectDecision::Stop;
        }

        match url.scheme() {
            "http" | "https" => {}
            _ => return RedirectDecision::Error("redirect to unsupported scheme"),
        }

        if previous.iter().any(|prev| prev.scheme() == "https") && url.scheme() != "https" {
            return RedirectDecision::Error("redirect downgraded from HTTPS");
        }

        if !url.username().is_empty() || url.password().is_some() {
            return RedirectDecision::Error("redirect URL must not contain credentials");
        }

        RedirectDecision::Follow
    }

    impl ReqwestTransport {
        pub fn new(base_url: impl AsRef<str>) -> Result<Self, ApiError> {
            let client = reqwest::Client::builder()
                .redirect(reqwest::redirect::Policy::none())
                .connect_timeout(Duration::from_secs(10))
                .timeout(Duration::from_secs(30))
                .build()
                .map_err(|err| {
                    ApiError::InvalidConfig(format!("failed to build reqwest client: {err}"))
                })?;
            Self::with_client(base_url, client)
        }

        pub fn with_client(
            base_url: impl AsRef<str>,
            client: reqwest::Client,
        ) -> Result<Self, ApiError> {
            let normalized = normalize_base_url(base_url.as_ref())?;
            let runtime = Arc::new(OwnedRuntime::new()?);
            Ok(Self {
                base_url: Some(normalized),
                client,
                runtime,
            })
        }

        pub fn without_base_url() -> Result<Self, ApiError> {
            let redirect_policy = reqwest::redirect::Policy::custom(|attempt| {
                match evaluate_redirect(attempt.url(), attempt.previous()) {
                    RedirectDecision::Follow => attempt.follow(),
                    RedirectDecision::Stop => attempt.stop(),
                    RedirectDecision::Error(msg) => attempt.error(msg),
                }
            });
            let client = reqwest::Client::builder()
                .redirect(redirect_policy)
                .connect_timeout(Duration::from_secs(10))
                .timeout(Duration::from_secs(30))
                .build()
                .map_err(|err| {
                    ApiError::InvalidConfig(format!("failed to build reqwest client: {err}"))
                })?;
            let runtime = Arc::new(OwnedRuntime::new()?);
            Ok(Self {
                base_url: None,
                client,
                runtime,
            })
        }

        pub fn base_url(&self) -> Option<&str> {
            self.base_url.as_deref()
        }

        fn resolve_url(&self, path: &str) -> Result<Url, ApiError> {
            if path.starts_with("http://") || path.starts_with("https://") {
                return Url::parse(path)
                    .map_err(|err| ApiError::InvalidConfig(format!("invalid request URL: {err}")));
            }

            let base = self.base_url.as_deref().ok_or_else(|| {
                ApiError::InvalidConfig(format!(
                    "relative request path `{path}` requires a configured base_url"
                ))
            })?;

            let combined = if path.starts_with('/') {
                format!("{base}{path}")
            } else {
                format!("{base}/{path}")
            };

            Url::parse(&combined)
                .map_err(|err| ApiError::InvalidConfig(format!("invalid request URL: {err}")))
        }
    }

    fn normalize_base_url(raw: &str) -> Result<String, ApiError> {
        let trimmed = raw.trim();
        if trimmed.is_empty() {
            return Err(ApiError::InvalidConfig(
                "base_url must not be empty".to_string(),
            ));
        }

        let parsed = Url::parse(trimmed).map_err(|err| {
            ApiError::InvalidConfig(format!("invalid base_url `{trimmed}`: {err}"))
        })?;

        match parsed.scheme() {
            "http" | "https" => {}
            scheme => {
                return Err(ApiError::InvalidConfig(format!(
                    "unsupported base_url scheme `{scheme}`"
                )));
            }
        }

        Ok(trimmed.trim_end_matches('/').to_string())
    }

    fn build_header_map(headers: &[(String, String)]) -> Result<HeaderMap, ApiError> {
        let mut map = HeaderMap::with_capacity(headers.len());
        for (name, value) in headers {
            let header_name = HeaderName::from_bytes(name.as_bytes()).map_err(|err| {
                ApiError::InvalidConfig(format!("invalid header name `{name}`: {err}"))
            })?;
            let header_value = HeaderValue::from_str(value).map_err(|err| {
                ApiError::InvalidConfig(format!("invalid header value for `{name}`: {err}"))
            })?;
            map.append(header_name, header_value);
        }
        Ok(map)
    }

    impl Transport for ReqwestTransport {
        fn send<'a>(
            &'a self,
            request: HttpRequest,
        ) -> BoxFuture<'a, Result<HttpResponse, ApiError>> {
            let url = match self.resolve_url(&request.path) {
                Ok(url) => url,
                Err(err) => return Box::pin(ready(Err(err))),
            };
            let headers = match build_header_map(&request.headers) {
                Ok(headers) => headers,
                Err(err) => return Box::pin(ready(Err(err))),
            };

            let method = request.method.to_reqwest();
            let body = request.body;
            let client = self.client.clone();
            let handle = self.runtime.handle().clone();

            Box::pin(async move {
                let task = AbortOnDrop::new(handle.spawn(async move {
                    let mut builder = client.request(method, url).headers(headers);
                    if let Some(bytes) = body {
                        builder = builder.body(bytes);
                    }

                    let response = builder.send().await.map_err(|err| {
                        let detail = if err.is_redirect()
                            && let Some(source) = std::error::Error::source(&err)
                        {
                            format!("{err}: {source}")
                        } else {
                            err.to_string()
                        };
                        ApiError::Transport(detail)
                    })?;

                    let status = response.status().as_u16();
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

                    let body_bytes = response
                        .bytes()
                        .await
                        .map_err(|err| ApiError::Transport(err.to_string()))?
                        .to_vec();

                    Ok(HttpResponse {
                        status,
                        headers: response_headers,
                        body: body_bytes,
                    })
                }));

                match task.join().await {
                    Ok(result) => result,
                    Err(err) => Err(ApiError::Transport(format!("HTTP task failed: {err}"))),
                }
            })
        }
    }
}

#[cfg(feature = "reqwest")]
pub use reqwest_impl::ReqwestTransport;

#[derive(Debug, Clone)]
enum StubEntry {
    Static(Result<HttpResponse, ApiError>),
    Sequence(VecDeque<Result<HttpResponse, ApiError>>),
}

#[derive(Debug, Default)]
pub struct StubTransport {
    stubs: Mutex<HashMap<(HttpMethod, String), StubEntry>>,
    requests: Mutex<Vec<HttpRequest>>,
}

impl StubTransport {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn stub_json(
        &self,
        method: HttpMethod,
        path: impl Into<String>,
        body: serde_json::Value,
    ) -> &Self {
        self.stub_response(method, path, HttpResponse::json(200, body))
    }

    pub fn with_json(
        self,
        method: HttpMethod,
        path: impl Into<String>,
        body: serde_json::Value,
    ) -> Self {
        self.stub_json(method, path, body);
        self
    }

    pub fn stub_status(
        &self,
        method: HttpMethod,
        path: impl Into<String>,
        status: u16,
        body: impl Into<Vec<u8>>,
    ) -> &Self {
        let response = HttpResponse {
            status,
            headers: Vec::new(),
            body: body.into(),
        };
        self.stub_response(method, path, response)
    }

    pub fn stub_response(
        &self,
        method: HttpMethod,
        path: impl Into<String>,
        response: HttpResponse,
    ) -> &Self {
        let mut stubs = self.stubs.lock().unwrap_or_else(|e| e.into_inner());
        stubs.insert((method, path.into()), StubEntry::Static(Ok(response)));
        self
    }

    pub fn with_response(
        self,
        method: HttpMethod,
        path: impl Into<String>,
        response: HttpResponse,
    ) -> Self {
        self.stub_response(method, path, response);
        self
    }

    pub fn stub_sequence(
        &self,
        method: HttpMethod,
        path: impl Into<String>,
        responses: impl IntoIterator<Item = HttpResponse>,
    ) -> &Self {
        let queue = responses.into_iter().map(Ok).collect();
        let mut stubs = self.stubs.lock().unwrap_or_else(|e| e.into_inner());
        stubs.insert((method, path.into()), StubEntry::Sequence(queue));
        self
    }

    pub fn with_sequence(
        self,
        method: HttpMethod,
        path: impl Into<String>,
        responses: impl IntoIterator<Item = HttpResponse>,
    ) -> Self {
        self.stub_sequence(method, path, responses);
        self
    }

    pub fn stub_error(
        &self,
        method: HttpMethod,
        path: impl Into<String>,
        error: ApiError,
    ) -> &Self {
        let mut stubs = self.stubs.lock().unwrap_or_else(|e| e.into_inner());
        stubs.insert((method, path.into()), StubEntry::Static(Err(error)));
        self
    }

    pub fn requests(&self) -> Vec<HttpRequest> {
        self.requests
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clone()
    }

    pub fn clear_requests(&self) {
        self.requests
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clear();
    }
}

impl Transport for StubTransport {
    fn send<'a>(&'a self, request: HttpRequest) -> BoxFuture<'a, Result<HttpResponse, ApiError>> {
        let key = (request.method, request.path.clone());
        {
            let mut requests = self.requests.lock().unwrap_or_else(|e| e.into_inner());
            requests.push(request);
        }
        let outcome = {
            let mut stubs = self.stubs.lock().unwrap_or_else(|e| e.into_inner());
            match stubs.get_mut(&key) {
                Some(StubEntry::Static(result)) => Some(result.clone()),
                Some(StubEntry::Sequence(queue)) => queue.pop_front(),
                None => None,
            }
        };
        Box::pin(ready(match outcome {
            Some(res) => res,
            None => Err(ApiError::NotFound(format!(
                "no stub registered for {:?} {}",
                key.0, key.1
            ))),
        }))
    }
}

#[cfg(test)]
mod tests {
    use std::io::{Read, Write};
    use std::net::TcpListener;
    use std::sync::Arc;
    use std::task::{Context, Poll, Wake, Waker};
    use std::thread;

    use serde_json::json;

    use super::*;

    fn block_on_ready<T>(mut future: BoxFuture<'_, T>) -> T {
        let mut cx = Context::from_waker(Waker::noop());
        match future.as_mut().poll(&mut cx) {
            Poll::Ready(value) => value,
            Poll::Pending => panic!("expected StubTransport future to resolve immediately"),
        }
    }

    #[cfg(feature = "reqwest")]
    struct ThreadWaker(thread::Thread);

    #[cfg(feature = "reqwest")]
    impl Wake for ThreadWaker {
        fn wake(self: Arc<Self>) {
            self.0.unpark();
        }
    }

    #[cfg(feature = "reqwest")]
    fn block_on_non_tokio<F: Future>(future: F) -> F::Output {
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

    #[cfg(feature = "reqwest")]
    fn spawn_one_shot_http_server(
        response_status_line: &'static str,
        response_body: &'static str,
    ) -> (String, thread::JoinHandle<String>) {
        spawn_one_shot_http_server_with_headers(response_status_line, "", response_body)
    }

    #[cfg(feature = "reqwest")]
    fn spawn_one_shot_http_server_with_headers(
        response_status_line: &'static str,
        extra_headers: &'static str,
        response_body: &'static str,
    ) -> (String, thread::JoinHandle<String>) {
        let listener = TcpListener::bind("127.0.0.1:0").expect("bind loopback listener");
        let addr = listener.local_addr().expect("local addr");
        let handle = thread::spawn(move || {
            let (mut stream, _) = listener.accept().expect("accept connection");
            stream
                .set_read_timeout(Some(Duration::from_secs(5)))
                .expect("set read timeout");

            let mut buf = Vec::new();
            let mut chunk = [0u8; 1024];
            let header_end = loop {
                let n = stream.read(&mut chunk).expect("read request");
                assert!(n > 0, "unexpected EOF reading request");
                buf.extend_from_slice(&chunk[..n]);
                if let Some(pos) = buf.windows(4).position(|w| w == b"\r\n\r\n") {
                    break pos + 4;
                }
            };

            let headers_str = String::from_utf8_lossy(&buf[..header_end]).into_owned();
            let content_length: usize = headers_str
                .lines()
                .find_map(|line| {
                    let (k, v) = line.split_once(':')?;
                    if k.eq_ignore_ascii_case("content-length") {
                        v.trim().parse().ok()
                    } else {
                        None
                    }
                })
                .unwrap_or(0);

            while buf.len() < header_end + content_length {
                let n = stream.read(&mut chunk).expect("read body");
                if n == 0 {
                    break;
                }
                buf.extend_from_slice(&chunk[..n]);
            }

            let raw_request = String::from_utf8_lossy(&buf).into_owned();
            let http_response = format!(
                "{response_status_line}\r\n{extra_headers}Content-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{response_body}",
                response_body.len()
            );
            stream
                .write_all(http_response.as_bytes())
                .expect("write response");
            stream.flush().expect("flush response");
            raw_request
        });

        (format!("http://{addr}"), handle)
    }

    #[test]
    fn stub_transport_returns_stubbed_json_and_records_requests() {
        let transport =
            StubTransport::new().with_json(HttpMethod::Get, "/api/v1/me", json!({ "ok": true }));
        transport.stub_status(HttpMethod::Delete, "/api/v1/items/1", 204, b"");

        let get_req = HttpRequest {
            method: HttpMethod::Get,
            path: "/api/v1/me".to_string(),
            headers: vec![(crate::ACCOUNT_HEADER.to_string(), "acme".to_string())],
            body: None,
        };
        let response = block_on_ready(transport.send(get_req.clone())).expect("stubbed response");
        assert_eq!(response.status, 200);
        assert_eq!(
            serde_json::from_slice::<serde_json::Value>(&response.body).unwrap(),
            json!({ "ok": true })
        );

        let delete_req = HttpRequest {
            method: HttpMethod::Delete,
            path: "/api/v1/items/1".to_string(),
            headers: Vec::new(),
            body: None,
        };
        let delete_res =
            block_on_ready(transport.send(delete_req.clone())).expect("stubbed status");
        assert_eq!(delete_res.status, 204);
        assert!(delete_res.body.is_empty());

        let missing_req = HttpRequest {
            method: HttpMethod::Post,
            path: "/api/v1/unknown".to_string(),
            headers: Vec::new(),
            body: None,
        };
        let err = block_on_ready(transport.send(missing_req.clone())).unwrap_err();
        assert!(matches!(err, ApiError::NotFound(_)));

        assert_eq!(transport.requests(), vec![get_req, delete_req, missing_req]);
    }

    #[test]
    fn stub_transport_sequence_drains_in_order() {
        let transport = StubTransport::new().with_sequence(
            HttpMethod::Get,
            "/api/v1/me",
            [
                HttpResponse::json(401, json!({ "errors": { "detail": "expired" } })),
                HttpResponse::json(200, json!({ "data": { "ok": true } })),
            ],
        );

        let req = HttpRequest {
            method: HttpMethod::Get,
            path: "/api/v1/me".to_string(),
            headers: Vec::new(),
            body: None,
        };

        let first = block_on_ready(transport.send(req.clone())).unwrap();
        assert_eq!(first.status, 401);

        let second = block_on_ready(transport.send(req.clone())).unwrap();
        assert_eq!(second.status, 200);

        let third = block_on_ready(transport.send(req)).unwrap_err();
        assert!(matches!(third, ApiError::NotFound(_)));
    }

    #[cfg(feature = "reqwest")]
    #[test]
    fn reqwest_transport_works_without_tokio_runtime_context() {
        let (base_url, server) =
            spawn_one_shot_http_server("HTTP/1.1 200 OK", r#"{"data":{"ok":true}}"#);

        assert!(tokio::runtime::Handle::try_current().is_err());

        let transport = ReqwestTransport::new(&base_url).expect("create transport");
        let response = block_on_non_tokio(transport.send(HttpRequest {
            method: HttpMethod::Post,
            path: "/api/v1/echo?flag=1".to_string(),
            headers: vec![
                ("Authorization".to_string(), "Bearer tok_123".to_string()),
                ("X-Goodbase-Account".to_string(), "acme".to_string()),
                ("Content-Type".to_string(), "application/json".to_string()),
            ],
            body: Some(br#"{"hello":"world"}"#.to_vec()),
        }))
        .expect("HTTP request succeeds from non-tokio executor");

        assert_eq!(response.status, 200);
        assert_eq!(
            serde_json::from_slice::<serde_json::Value>(&response.body).unwrap(),
            json!({ "data": { "ok": true } })
        );

        let raw_req = server.join().expect("server thread finished");
        assert!(raw_req.starts_with("POST /api/v1/echo?flag=1 HTTP/1.1\r\n"));
        assert!(
            raw_req
                .to_ascii_lowercase()
                .contains("authorization: bearer tok_123")
        );
        assert!(
            raw_req
                .to_ascii_lowercase()
                .contains("x-goodbase-account: acme")
        );
        assert!(raw_req.ends_with(r#"{"hello":"world"}"#));
    }

    #[cfg(feature = "reqwest")]
    #[tokio::test]
    async fn reqwest_transport_works_and_drops_cleanly_inside_tokio_runtime() {
        let (base_url, server) =
            spawn_one_shot_http_server("HTTP/1.1 200 OK", r#"{"data":{"hello":"tokio"}}"#);

        let transport = ReqwestTransport::new(format!("{base_url}/")).expect("create transport");
        let response = transport
            .send(HttpRequest {
                method: HttpMethod::Get,
                path: "/api/v1/me".to_string(),
                headers: vec![("Accept".to_string(), "application/json".to_string())],
                body: None,
            })
            .await
            .expect("HTTP request succeeds inside tokio");

        assert_eq!(response.status, 200);
        assert_eq!(
            serde_json::from_slice::<serde_json::Value>(&response.body).unwrap(),
            json!({ "data": { "hello": "tokio" } })
        );

        let raw_req = server.join().expect("server thread finished");
        assert!(raw_req.starts_with("GET /api/v1/me HTTP/1.1\r\n"));
        drop(transport);
    }

    #[cfg(feature = "reqwest")]
    #[tokio::test]
    async fn reqwest_transport_validates_base_url_and_preserves_prefix() {
        assert!(matches!(
            ReqwestTransport::new(""),
            Err(ApiError::InvalidConfig(_))
        ));
        assert!(matches!(
            ReqwestTransport::new("ftp://example.com"),
            Err(ApiError::InvalidConfig(_))
        ));

        let (base_url, server) =
            spawn_one_shot_http_server("HTTP/1.1 200 OK", r#"{"data":{"ok":true}}"#);
        let transport = ReqwestTransport::new(format!("{base_url}/subpath/")).unwrap();
        let response = transport
            .send(HttpRequest {
                method: HttpMethod::Get,
                path: "/api/v1/me?a=1".to_string(),
                headers: Vec::new(),
                body: None,
            })
            .await
            .expect("request with base URL prefix succeeds");
        assert_eq!(response.status, 200);

        let raw_req = server.join().expect("server thread finished");
        assert!(
            raw_req.starts_with("GET /subpath/api/v1/me?a=1 HTTP/1.1\r\n"),
            "unexpected request line: {raw_req}"
        );
    }

    #[cfg(feature = "reqwest")]
    #[tokio::test]
    async fn reqwest_transport_new_returns_302_without_following_redirects() {
        let (base_url, server) = spawn_one_shot_http_server_with_headers(
            "HTTP/1.1 302 Found",
            "Location: https://evil.example.com/leak\r\n",
            r#"{"redirect":true}"#,
        );

        let transport = ReqwestTransport::new(&base_url).expect("create transport");
        let response = transport
            .send(HttpRequest {
                method: HttpMethod::Get,
                path: "/api/v1/me".to_string(),
                headers: vec![
                    ("Authorization".to_string(), "Bearer tok_secret".to_string()),
                    ("X-Goodbase-Account".to_string(), "acme".to_string()),
                ],
                body: None,
            })
            .await
            .expect("302 response should be returned directly");

        assert_eq!(response.status, 302);
        assert!(response.headers.iter().any(|(k, v)| {
            k.eq_ignore_ascii_case("location") && v == "https://evil.example.com/leak"
        }));

        let raw_req = server.join().expect("server thread finished");
        assert!(raw_req.starts_with("GET /api/v1/me HTTP/1.1\r\n"));
    }

    #[cfg(feature = "reqwest")]
    #[test]
    fn redirect_policy_rejects_https_downgrade_userinfo_non_http_and_excess_hops() {
        use reqwest_impl::{RedirectDecision, evaluate_redirect};

        let https_prev = vec![Url::parse("https://cdn.example.com/start").unwrap()];
        let http_prev = vec![Url::parse("http://127.0.0.1:4000/start").unwrap()];

        assert_eq!(
            evaluate_redirect(
                &Url::parse("https://cdn.example.com/next").unwrap(),
                &https_prev
            ),
            RedirectDecision::Follow
        );
        assert_eq!(
            evaluate_redirect(
                &Url::parse("https://cdn.example.com/upgraded").unwrap(),
                &http_prev
            ),
            RedirectDecision::Follow
        );
        assert_eq!(
            evaluate_redirect(
                &Url::parse("http://cdn.example.com/downgrade").unwrap(),
                &https_prev
            ),
            RedirectDecision::Error("redirect downgraded from HTTPS")
        );
        assert_eq!(
            evaluate_redirect(
                &Url::parse("ftp://files.example.com/archive.tar").unwrap(),
                &http_prev
            ),
            RedirectDecision::Error("redirect to unsupported scheme")
        );
        assert_eq!(
            evaluate_redirect(&Url::parse("file:///etc/passwd").unwrap(), &https_prev),
            RedirectDecision::Error("redirect to unsupported scheme")
        );
        assert_eq!(
            evaluate_redirect(
                &Url::parse("https://user:pass@cdn.example.com/file").unwrap(),
                &https_prev
            ),
            RedirectDecision::Error("redirect URL must not contain credentials")
        );
        assert_eq!(
            evaluate_redirect(
                &Url::parse("https://user@cdn.example.com/file").unwrap(),
                &https_prev
            ),
            RedirectDecision::Error("redirect URL must not contain credentials")
        );

        let five_hops: Vec<Url> = (0..5)
            .map(|i| Url::parse(&format!("https://cdn.example.com/hop/{i}")).unwrap())
            .collect();
        assert_eq!(
            evaluate_redirect(
                &Url::parse("https://cdn.example.com/hop/5").unwrap(),
                &five_hops
            ),
            RedirectDecision::Stop
        );
        assert_eq!(
            evaluate_redirect(
                &Url::parse("https://cdn.example.com/hop/4").unwrap(),
                &five_hops[..4]
            ),
            RedirectDecision::Follow
        );
    }

    #[cfg(feature = "reqwest")]
    #[tokio::test]
    async fn reqwest_transport_without_base_url_rejects_disallowed_redirect_targets() {
        let (base_url, server) = spawn_one_shot_http_server_with_headers(
            "HTTP/1.1 302 Found",
            "Location: ftp://files.example.com/object\r\n",
            "",
        );

        let transport = ReqwestTransport::without_base_url().expect("create transport");
        let err = transport
            .send(HttpRequest {
                method: HttpMethod::Get,
                path: format!("{base_url}/download"),
                headers: Vec::new(),
                body: None,
            })
            .await
            .unwrap_err();

        server.join().expect("server thread finished");
        match err {
            ApiError::Transport(msg) => {
                assert!(msg.contains("redirect to unsupported scheme"), "{msg}");
            }
            other => panic!("expected Transport error, got {other:?}"),
        }
    }
}
