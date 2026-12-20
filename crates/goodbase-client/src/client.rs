use std::fmt;
use std::sync::{Arc, RwLock};

use serde::Serialize;
use serde::de::DeserializeOwned;

use crate::ACCOUNT_HEADER;
use crate::error::ApiError;
use crate::resources::{
    AccountSettingsResource, AccountsResource, FilesResource, MeResource,
    NotificationDigestResource, NotificationKindsResource, NotificationPreferencesResource,
    NotificationsResource, PreferencesResource, SocketTokenResource,
};
#[cfg(feature = "reqwest")]
use crate::transport::ReqwestTransport;
use crate::transport::{BoxFuture, HttpMethod, HttpRequest, HttpResponse, Transport};

/// Supplies the current Bearer access token and optional identity version.
pub trait TokenProvider: Send + Sync {
    fn access_token(&self) -> Option<String>;

    /// Monotonically increasing identity version. Changing this when switching
    /// users or signing out prevents in-flight 401 responses from refreshing or
    /// retrying under a stale identity.
    fn identity_version(&self) -> u64 {
        0
    }

    /// Invoked after a single-flight token refresh succeeds so the provider can
    /// persist or cache the newly issued access token.
    fn set_access_token(&self, _token: String) {}
}

/// Simple thread-safe in-memory [`TokenProvider`] used by [`Client::with_static_token`].
#[derive(Debug, Default)]
pub struct StaticTokenProvider {
    token: RwLock<Option<String>>,
}

impl StaticTokenProvider {
    pub fn new(token: impl Into<String>) -> Self {
        Self {
            token: RwLock::new(Some(token.into())),
        }
    }
}

impl TokenProvider for StaticTokenProvider {
    fn access_token(&self) -> Option<String> {
        self.token.read().unwrap_or_else(|e| e.into_inner()).clone()
    }

    fn set_access_token(&self, token: String) {
        *self.token.write().unwrap_or_else(|e| e.into_inner()) = Some(token);
    }
}

/// Async token refresher invoked on HTTP 401 responses with single-flight coalescing.
///
/// Return `Ok(Some(new_access_token))` to retry the failed request once with the
/// rotated token, or `Ok(None)` / `Err(_)` when the session cannot be refreshed.
pub trait TokenRefresher: Send + Sync {
    fn refresh<'a>(&'a self) -> BoxFuture<'a, Result<Option<String>, ApiError>>;
}

/// Returns `true` when `path` is one of the Goodbase user-scoped endpoints that
/// must never receive `X-Goodbase-Account`.
pub fn is_user_scoped_path(path: &str) -> bool {
    let pathname = extract_pathname(path);
    let trimmed = pathname.trim_end_matches('/');
    matches!(
        trimmed,
        "/api/v1/accounts" | "/api/v1/socket_token" | "/api/v1/openapi"
    ) || trimmed
        .strip_prefix("/api/v1/me/push-devices/")
        .is_some_and(|id| !id.contains('/'))
}

/// Returns `true` when `path` is an account-scoped `/api/v1/*` path that should
/// receive `X-Goodbase-Account`.
pub fn is_account_scoped_path(path: &str) -> bool {
    let pathname = extract_pathname(path);
    pathname.starts_with("/api/v1/") && !is_user_scoped_path(pathname)
}

fn extract_pathname(path: &str) -> &str {
    let without_origin = if let Some((_, rest)) = path
        .split_once("://")
        .filter(|(scheme, _)| *scheme == "http" || *scheme == "https")
    {
        match rest.find('/') {
            Some(slash_pos) => &rest[slash_pos..],
            None => "/",
        }
    } else {
        path
    };

    without_origin
        .split(['?', '#'])
        .next()
        .unwrap_or(without_origin)
}

#[derive(Default)]
struct RefreshState {
    last_outcome: Option<RefreshOutcome>,
}

#[derive(Clone)]
struct RefreshOutcome {
    identity: u64,
    replaced_token: String,
    next_token: Option<String>,
}

#[derive(Clone)]
pub struct Client {
    base_url: String,
    transport: Arc<dyn Transport>,
    token_provider: Option<Arc<dyn TokenProvider>>,
    refresher: Option<Arc<dyn TokenRefresher>>,
    on_auth_expired: Option<Arc<dyn Fn() + Send + Sync>>,
    refresh_state: Arc<tokio::sync::Mutex<RefreshState>>,
}

impl Client {
    pub fn new(base_url: impl Into<String>, transport: Arc<dyn Transport>) -> Self {
        Self {
            base_url: base_url.into(),
            transport,
            token_provider: None,
            refresher: None,
            on_auth_expired: None,
            refresh_state: Arc::new(tokio::sync::Mutex::new(RefreshState::default())),
        }
    }

    /// Creates a production [`Client`] backed by [`ReqwestTransport`].
    #[cfg(feature = "reqwest")]
    pub fn reqwest(base_url: impl Into<String>) -> Result<Self, ApiError> {
        let base_url = base_url.into();
        let transport = ReqwestTransport::new(&base_url)?;
        Ok(Self::new(base_url, Arc::new(transport)))
    }

    pub fn with_static_token(self, token: impl Into<String>) -> Self {
        self.with_token_provider(Arc::new(StaticTokenProvider::new(token)))
    }

    pub fn with_token_provider(mut self, provider: Arc<dyn TokenProvider>) -> Self {
        self.token_provider = Some(provider);
        self
    }

    pub fn with_refresher(mut self, refresher: Arc<dyn TokenRefresher>) -> Self {
        self.refresher = Some(refresher);
        self
    }

    pub fn with_on_auth_expired<F>(mut self, callback: F) -> Self
    where
        F: Fn() + Send + Sync + 'static,
    {
        self.on_auth_expired = Some(Arc::new(callback));
        self
    }

    pub fn base_url(&self) -> &str {
        &self.base_url
    }

    pub fn transport(&self) -> &Arc<dyn Transport> {
        &self.transport
    }

    /// Selects the account to act on with `X-Goodbase-Account`.
    ///
    /// Use this with a user's OAuth access token, or an admin API key that has
    /// cross-account access. The API refuses the header from a service account:
    /// use [`Client::for_bound_account`] there.
    pub fn for_account(&self, account_slug: impl Into<String>) -> AccountClient {
        AccountClient {
            client: self.clone(),
            account_slug: Some(account_slug.into()),
        }
    }

    /// Acts on the one account this client's credential belongs to, such as with
    /// a service account API key. Never sends `X-Goodbase-Account`.
    ///
    /// `me().show()` returns the account.
    pub fn for_bound_account(&self) -> AccountClient {
        AccountClient {
            client: self.clone(),
            account_slug: None,
        }
    }

    /// User-scoped accounts resource (`GET /api/v1/accounts`).
    pub fn accounts(&self) -> AccountsResource<'_> {
        AccountsResource::new(self)
    }

    /// User-scoped WebSocket handshake token resource (`POST /api/v1/socket_token`).
    pub fn socket_token(&self) -> SocketTokenResource<'_> {
        SocketTokenResource::new(self)
    }

    /// Executes an HTTP request with Bearer auth injection, single-flight 401
    /// token refresh + one-time retry, and Goodbase API error parsing.
    pub async fn send(&self, request: HttpRequest) -> Result<HttpResponse, ApiError> {
        self.execute(request, None).await
    }

    pub async fn get_json<T: DeserializeOwned>(&self, path: &str) -> Result<T, ApiError> {
        let response = self
            .send(HttpRequest {
                method: HttpMethod::Get,
                path: path.to_string(),
                headers: Vec::new(),
                body: None,
            })
            .await?;
        decode_json(&response.body)
    }

    pub async fn post_json<B: Serialize, T: DeserializeOwned>(
        &self,
        path: &str,
        body: &B,
    ) -> Result<T, ApiError> {
        let payload = encode_json(body)?;
        let response = self
            .send(HttpRequest {
                method: HttpMethod::Post,
                path: path.to_string(),
                headers: vec![("Content-Type".to_string(), "application/json".to_string())],
                body: Some(payload),
            })
            .await?;
        decode_json(&response.body)
    }

    pub async fn post_empty_json<T: DeserializeOwned>(&self, path: &str) -> Result<T, ApiError> {
        let response = self
            .send(HttpRequest {
                method: HttpMethod::Post,
                path: path.to_string(),
                headers: Vec::new(),
                body: None,
            })
            .await?;
        decode_json(&response.body)
    }

    pub async fn patch_json<B: Serialize, T: DeserializeOwned>(
        &self,
        path: &str,
        body: &B,
    ) -> Result<T, ApiError> {
        let payload = encode_json(body)?;
        let response = self
            .send(HttpRequest {
                method: HttpMethod::Patch,
                path: path.to_string(),
                headers: vec![("Content-Type".to_string(), "application/json".to_string())],
                body: Some(payload),
            })
            .await?;
        decode_json(&response.body)
    }

    pub async fn put_json<B: Serialize, T: DeserializeOwned>(
        &self,
        path: &str,
        body: &B,
    ) -> Result<T, ApiError> {
        let payload = encode_json(body)?;
        let response = self
            .send(HttpRequest {
                method: HttpMethod::Put,
                path: path.to_string(),
                headers: vec![("Content-Type".to_string(), "application/json".to_string())],
                body: Some(payload),
            })
            .await?;
        decode_json(&response.body)
    }

    pub async fn delete(&self, path: &str) -> Result<(), ApiError> {
        self.send(HttpRequest {
            method: HttpMethod::Delete,
            path: path.to_string(),
            headers: Vec::new(),
            body: None,
        })
        .await?;
        Ok(())
    }

    pub(crate) async fn execute(
        &self,
        base_request: HttpRequest,
        account_slug: Option<&str>,
    ) -> Result<HttpResponse, ApiError> {
        let identity = self
            .token_provider
            .as_ref()
            .map(|provider| provider.identity_version())
            .unwrap_or(0);
        let initial_token = self
            .token_provider
            .as_ref()
            .and_then(|provider| provider.access_token())
            .filter(|token| !token.is_empty());

        let first_request =
            prepare_request(&base_request, initial_token.as_deref(), account_slug, false);
        let response = self.transport.send(first_request).await?;

        if response.status != 401 {
            return check_response(response);
        }

        let (Some(refresher), Some(provider), Some(failed_token)) = (
            self.refresher.as_ref(),
            self.token_provider.as_ref(),
            initial_token,
        ) else {
            return Err(ApiError::Unauthorized);
        };

        if provider.identity_version() != identity {
            return Err(ApiError::Unauthorized);
        }

        let current_token = provider.access_token().filter(|token| !token.is_empty());
        let Some(current_token) = current_token else {
            return Err(ApiError::Unauthorized);
        };

        let next_token = if current_token != failed_token {
            Some(current_token)
        } else {
            self.refresh_single_flight(provider, refresher, identity, failed_token)
                .await
        };

        let Some(next_token) = next_token else {
            return Err(ApiError::Unauthorized);
        };

        if provider.identity_version() != identity {
            return Err(ApiError::Unauthorized);
        }

        let retry_request = prepare_request(&base_request, Some(&next_token), account_slug, true);
        let retry_response = self.transport.send(retry_request).await?;
        check_response(retry_response)
    }

    async fn refresh_single_flight(
        &self,
        provider: &Arc<dyn TokenProvider>,
        refresher: &Arc<dyn TokenRefresher>,
        identity: u64,
        failed_token: String,
    ) -> Option<String> {
        let (result, notify_expired) = {
            let mut state = self.refresh_state.lock().await;

            if provider.identity_version() != identity {
                return None;
            }

            if let Some(current) = provider.access_token().filter(|token| !token.is_empty())
                && current != failed_token
            {
                return Some(current);
            }

            if let Some(last) = &state.last_outcome
                && last.identity == identity
                && last.replaced_token == failed_token
            {
                return last.next_token.clone();
            }

            let refreshed = match refresher.refresh().await {
                Ok(Some(token)) if !token.is_empty() => Some(token),
                Ok(_) | Err(_) => None,
            };

            if let Some(ref new_token) = refreshed {
                if provider.identity_version() == identity {
                    provider.set_access_token(new_token.clone());
                }
                state.last_outcome = Some(RefreshOutcome {
                    identity,
                    replaced_token: failed_token,
                    next_token: Some(new_token.clone()),
                });
                (Some(new_token.clone()), false)
            } else {
                state.last_outcome = Some(RefreshOutcome {
                    identity,
                    replaced_token: failed_token,
                    next_token: None,
                });
                let still_same_identity =
                    provider.identity_version() == identity || provider.access_token().is_none();
                (None, still_same_identity)
            }
        };

        if notify_expired && let Some(callback) = &self.on_auth_expired {
            callback();
        }

        result
    }
}

impl fmt::Debug for Client {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("Client")
            .field("base_url", &self.base_url)
            .finish_non_exhaustive()
    }
}

#[derive(Clone, Debug)]
pub struct AccountClient {
    client: Client,
    account_slug: Option<String>,
}

impl AccountClient {
    /// The slug given to [`Client::for_account`], or `None` for a client from
    /// [`Client::for_bound_account`].
    pub fn account_slug(&self) -> Option<&str> {
        self.account_slug.as_deref()
    }

    pub fn client(&self) -> &Client {
        &self.client
    }

    /// Account-scoped identity resource (`GET /api/v1/me`).
    pub fn me(&self) -> MeResource<'_> {
        MeResource::new(self)
    }

    /// Account-scoped files resource (`/api/v1/files`).
    pub fn files(&self) -> FilesResource<'_> {
        FilesResource::new(self)
    }

    /// Account-scoped notifications resource (`/api/v1/me/notifications`).
    pub fn notifications(&self) -> NotificationsResource<'_> {
        NotificationsResource::new(self)
    }

    /// Account-scoped notification preferences resource (`/api/v1/me/notification-preferences`).
    pub fn notification_preferences(&self) -> NotificationPreferencesResource<'_> {
        NotificationPreferencesResource::new(self)
    }

    /// Account-scoped notification digest resource (`/api/v1/me/notification-digest`).
    pub fn notification_digest(&self) -> NotificationDigestResource<'_> {
        NotificationDigestResource::new(self)
    }

    /// Account-scoped notification kinds resource (`/api/v1/notification-kinds`).
    pub fn notification_kinds(&self) -> NotificationKindsResource<'_> {
        NotificationKindsResource::new(self)
    }

    /// Account-scoped settings resource (`/api/v1/account/settings`).
    pub fn account_settings(&self) -> AccountSettingsResource<'_> {
        AccountSettingsResource::new(self)
    }

    /// Account-scoped personal preferences resource (`/api/v1/me/preferences`).
    pub fn preferences(&self) -> PreferencesResource<'_> {
        PreferencesResource::new(self)
    }

    /// Executes an account-scoped HTTP request. Automatically injects
    /// `X-Goodbase-Account: <slug>` on account-scoped paths and never sends it
    /// on user-scoped endpoints (`/api/v1/accounts`, `/api/v1/socket_token`,
    /// `/api/v1/openapi`). A client from [`Client::for_bound_account`] never
    /// sends it, even when `request` carries it.
    pub async fn send(&self, mut request: HttpRequest) -> Result<HttpResponse, ApiError> {
        if self.account_slug.is_none() {
            remove_header(&mut request.headers, ACCOUNT_HEADER);
        }
        self.client
            .execute(request, self.account_slug.as_deref())
            .await
    }

    pub async fn get_json<T: DeserializeOwned>(&self, path: &str) -> Result<T, ApiError> {
        let response = self
            .send(HttpRequest {
                method: HttpMethod::Get,
                path: path.to_string(),
                headers: Vec::new(),
                body: None,
            })
            .await?;
        decode_json(&response.body)
    }

    pub async fn post_json<B: Serialize, T: DeserializeOwned>(
        &self,
        path: &str,
        body: &B,
    ) -> Result<T, ApiError> {
        let payload = encode_json(body)?;
        let response = self
            .send(HttpRequest {
                method: HttpMethod::Post,
                path: path.to_string(),
                headers: vec![("Content-Type".to_string(), "application/json".to_string())],
                body: Some(payload),
            })
            .await?;
        decode_json(&response.body)
    }

    pub async fn patch_json<B: Serialize, T: DeserializeOwned>(
        &self,
        path: &str,
        body: &B,
    ) -> Result<T, ApiError> {
        let payload = encode_json(body)?;
        let response = self
            .send(HttpRequest {
                method: HttpMethod::Patch,
                path: path.to_string(),
                headers: vec![("Content-Type".to_string(), "application/json".to_string())],
                body: Some(payload),
            })
            .await?;
        decode_json(&response.body)
    }

    pub async fn put_json<B: Serialize, T: DeserializeOwned>(
        &self,
        path: &str,
        body: &B,
    ) -> Result<T, ApiError> {
        let payload = encode_json(body)?;
        let response = self
            .send(HttpRequest {
                method: HttpMethod::Put,
                path: path.to_string(),
                headers: vec![("Content-Type".to_string(), "application/json".to_string())],
                body: Some(payload),
            })
            .await?;
        decode_json(&response.body)
    }

    pub async fn delete(&self, path: &str) -> Result<(), ApiError> {
        self.send(HttpRequest {
            method: HttpMethod::Delete,
            path: path.to_string(),
            headers: Vec::new(),
            body: None,
        })
        .await?;
        Ok(())
    }
}

fn prepare_request(
    base: &HttpRequest,
    token: Option<&str>,
    account_slug: Option<&str>,
    is_retry: bool,
) -> HttpRequest {
    let mut request = base.clone();

    if !has_header(&request.headers, "accept") {
        request
            .headers
            .push(("Accept".to_string(), "application/json".to_string()));
    }

    if let Some(token) = token {
        if is_retry {
            set_header(
                &mut request.headers,
                "Authorization",
                format!("Bearer {token}"),
            );
        } else if !has_header(&request.headers, "authorization") {
            request
                .headers
                .push(("Authorization".to_string(), format!("Bearer {token}")));
        }
    }

    if is_user_scoped_path(&request.path) {
        remove_header(&mut request.headers, ACCOUNT_HEADER);
    } else if let Some(slug) = account_slug
        && is_account_scoped_path(&request.path)
        && !has_header(&request.headers, ACCOUNT_HEADER)
    {
        request
            .headers
            .push((ACCOUNT_HEADER.to_string(), slug.to_string()));
    }

    request
}

fn has_header(headers: &[(String, String)], name: &str) -> bool {
    headers
        .iter()
        .any(|(existing, _)| existing.eq_ignore_ascii_case(name))
}

fn set_header(headers: &mut Vec<(String, String)>, name: &str, value: String) {
    remove_header(headers, name);
    headers.push((name.to_string(), value));
}

fn remove_header(headers: &mut Vec<(String, String)>, name: &str) {
    headers.retain(|(existing, _)| !existing.eq_ignore_ascii_case(name));
}

fn check_response(response: HttpResponse) -> Result<HttpResponse, ApiError> {
    if (200..300).contains(&response.status) {
        Ok(response)
    } else {
        Err(ApiError::from_http_response(
            response.status,
            &response.body,
        ))
    }
}

fn encode_json<B: Serialize>(body: &B) -> Result<Vec<u8>, ApiError> {
    serde_json::to_vec(body)
        .map_err(|err| ApiError::InvalidConfig(format!("failed to serialize request body: {err}")))
}

fn decode_json<T: DeserializeOwned>(body: &[u8]) -> Result<T, ApiError> {
    serde_json::from_slice(body).map_err(|err| ApiError::Decode(err.to_string()))
}

#[cfg(test)]
mod tests {
    use std::sync::atomic::{AtomicU64, AtomicUsize, Ordering};
    use std::sync::{Arc, RwLock};
    use std::time::Duration;

    use serde_json::json;

    use crate::transport::StubTransport;

    use super::*;

    struct TestTokenProvider {
        token: RwLock<Option<String>>,
        identity: AtomicU64,
    }

    impl TestTokenProvider {
        fn new(token: Option<&str>, identity: u64) -> Self {
            Self {
                token: RwLock::new(token.map(str::to_string)),
                identity: AtomicU64::new(identity),
            }
        }

        fn switch_identity(&self, token: Option<&str>, identity: u64) {
            *self.token.write().unwrap() = token.map(str::to_string);
            self.identity.store(identity, Ordering::SeqCst);
        }
    }

    impl TokenProvider for TestTokenProvider {
        fn access_token(&self) -> Option<String> {
            self.token.read().unwrap().clone()
        }

        fn identity_version(&self) -> u64 {
            self.identity.load(Ordering::SeqCst)
        }

        fn set_access_token(&self, token: String) {
            *self.token.write().unwrap() = Some(token);
        }
    }

    struct DelayedRefresher {
        calls: AtomicUsize,
        result: Option<String>,
        delay: Duration,
    }

    impl TokenRefresher for DelayedRefresher {
        fn refresh<'a>(&'a self) -> BoxFuture<'a, Result<Option<String>, ApiError>> {
            self.calls.fetch_add(1, Ordering::SeqCst);
            let result = self.result.clone();
            let delay = self.delay;
            Box::pin(async move {
                tokio::time::sleep(delay).await;
                Ok(result)
            })
        }
    }

    struct AuthCheckingTransport {
        expected_token: String,
        requests: std::sync::Mutex<Vec<HttpRequest>>,
    }

    impl AuthCheckingTransport {
        fn new(expected_token: &str) -> Self {
            Self {
                expected_token: expected_token.to_string(),
                requests: std::sync::Mutex::new(Vec::new()),
            }
        }

        fn requests(&self) -> Vec<HttpRequest> {
            self.requests.lock().unwrap().clone()
        }
    }

    impl Transport for AuthCheckingTransport {
        fn send<'a>(
            &'a self,
            request: HttpRequest,
        ) -> BoxFuture<'a, Result<HttpResponse, ApiError>> {
            let expected = format!("Bearer {}", self.expected_token);
            let authorized = request
                .headers
                .iter()
                .any(|(k, v)| k.eq_ignore_ascii_case("authorization") && v == &expected);
            self.requests.lock().unwrap().push(request);

            Box::pin(async move {
                if authorized {
                    Ok(HttpResponse::json(200, json!({ "ok": true })))
                } else {
                    Ok(HttpResponse::json(
                        401,
                        json!({ "errors": { "detail": "Token expired" } }),
                    ))
                }
            })
        }
    }

    #[test]
    fn client_for_account_preserves_base_url_transport_and_slug() {
        let transport: Arc<dyn Transport> = Arc::new(StubTransport::new());
        let client = Client::new("https://api.example.com", Arc::clone(&transport));

        assert_eq!(client.base_url(), "https://api.example.com");
        assert!(Arc::ptr_eq(client.transport(), &transport));

        let account = client.for_account("acme");
        assert_eq!(account.account_slug(), Some("acme"));
        assert_eq!(client.for_bound_account().account_slug(), None);
        assert_eq!(account.client().base_url(), "https://api.example.com");
        assert!(Arc::ptr_eq(account.client().transport(), &transport));
    }

    #[test]
    fn path_scoping_matches_goodbase_rules() {
        assert!(is_user_scoped_path("/api/v1/accounts"));
        assert!(is_user_scoped_path("/api/v1/accounts?page=1"));
        assert!(is_user_scoped_path("/api/v1/socket_token"));
        assert!(is_user_scoped_path("/api/v1/openapi"));
        assert!(is_user_scoped_path("/api/v1/me/push-devices/device-1"));
        assert!(is_account_scoped_path(
            "/api/v1/me/push-devices/device-1/log"
        ));
        assert!(is_user_scoped_path(
            "https://app.example.com/api/v1/accounts"
        ));

        assert!(!is_account_scoped_path("/api/v1/accounts"));
        assert!(!is_account_scoped_path("/api/v1/socket_token"));
        assert!(!is_account_scoped_path("/api/v1/openapi"));

        assert!(is_account_scoped_path("/api/v1/me"));
        assert!(is_account_scoped_path("/api/v1/files"));
        assert!(is_account_scoped_path(
            "/api/v1/me/notifications?unread=true"
        ));
        assert!(is_account_scoped_path("/api/v1/account/settings"));
    }

    #[tokio::test]
    async fn account_client_injects_account_header_only_on_account_scoped_paths() {
        let stub = Arc::new(
            StubTransport::new()
                .with_json(HttpMethod::Get, "/api/v1/me", json!({ "ok": true }))
                .with_json(HttpMethod::Get, "/api/v1/accounts", json!({ "ok": true }))
                .with_json(
                    HttpMethod::Post,
                    "/api/v1/socket_token",
                    json!({ "ok": true }),
                )
                .with_json(HttpMethod::Get, "/api/v1/openapi", json!({ "ok": true })),
        );

        let account = Client::new("https://api.example.com", stub.clone())
            .with_static_token("tok_abc")
            .for_account("acme");

        let _: serde_json::Value = account.get_json("/api/v1/me").await.unwrap();
        let _: serde_json::Value = account.get_json("/api/v1/accounts").await.unwrap();
        let _: serde_json::Value = account
            .post_json("/api/v1/socket_token", &json!({}))
            .await
            .unwrap();
        let _: serde_json::Value = account.get_json("/api/v1/openapi").await.unwrap();

        let requests = stub.requests();
        assert_eq!(requests.len(), 4);

        assert!(
            requests[0]
                .headers
                .iter()
                .any(|(k, v)| k == "Authorization" && v == "Bearer tok_abc")
        );
        assert!(
            requests[0]
                .headers
                .iter()
                .any(|(k, v)| k == ACCOUNT_HEADER && v == "acme")
        );

        for req in &requests[1..] {
            assert!(
                !req.headers
                    .iter()
                    .any(|(k, _)| k.eq_ignore_ascii_case(ACCOUNT_HEADER)),
                "user-scoped path `{}` must not receive {ACCOUNT_HEADER}",
                req.path
            );
        }
    }

    #[tokio::test]
    async fn bound_account_client_never_sends_the_account_header() {
        let stub = Arc::new(StubTransport::new().with_json(
            HttpMethod::Get,
            "/api/v1/me",
            json!({ "ok": true }),
        ));
        let client = Client::new("https://api.example.com", stub.clone()).with_static_token("key");
        let request = || HttpRequest {
            method: HttpMethod::Get,
            path: "/api/v1/me".to_string(),
            headers: vec![(ACCOUNT_HEADER.to_string(), "other".to_string())],
            body: None,
        };

        let bound = client.for_bound_account();
        let _: serde_json::Value = bound.get_json("/api/v1/me").await.unwrap();
        bound.send(request()).await.unwrap();
        client.for_account("acme").send(request()).await.unwrap();

        let sent: Vec<_> = stub
            .requests()
            .into_iter()
            .map(|req| {
                assert!(
                    req.headers
                        .contains(&("Authorization".to_string(), "Bearer key".to_string()))
                );
                req.headers
                    .into_iter()
                    .find(|(name, _)| name.eq_ignore_ascii_case(ACCOUNT_HEADER))
                    .map(|(_, slug)| slug)
            })
            .collect();
        assert_eq!(sent, [None, None, Some("other".to_string())]);
    }

    #[tokio::test]
    async fn concurrent_401s_coalesce_into_single_flight_refresh_and_retry_once() {
        let transport = Arc::new(AuthCheckingTransport::new("tok_fresh"));
        let provider = Arc::new(TestTokenProvider::new(Some("tok_expired"), 1));
        let refresher = Arc::new(DelayedRefresher {
            calls: AtomicUsize::new(0),
            result: Some("tok_fresh".to_string()),
            delay: Duration::from_millis(30),
        });
        let expired_calls = Arc::new(AtomicUsize::new(0));
        let expired_counter = Arc::clone(&expired_calls);

        let client = Client::new("https://api.example.com", transport.clone())
            .with_token_provider(provider.clone())
            .with_refresher(refresher.clone())
            .with_on_auth_expired(move || {
                expired_counter.fetch_add(1, Ordering::SeqCst);
            });

        let account = client.for_account("acme");

        let mut tasks = Vec::new();
        for idx in 0..5 {
            let acct = account.clone();
            tasks.push(tokio::spawn(async move {
                acct.get_json::<serde_json::Value>(&format!("/api/v1/items/{idx}"))
                    .await
            }));
        }

        for task in tasks {
            let value = task.await.unwrap().expect("retried request should succeed");
            assert_eq!(value, json!({ "ok": true }));
        }

        assert_eq!(refresher.calls.load(Ordering::SeqCst), 1);
        assert_eq!(expired_calls.load(Ordering::SeqCst), 0);
        assert_eq!(provider.access_token().as_deref(), Some("tok_fresh"));

        assert_eq!(transport.requests().len(), 10);

        let value: serde_json::Value = account.get_json("/api/v1/items/next").await.unwrap();
        assert_eq!(value, json!({ "ok": true }));
        assert_eq!(refresher.calls.load(Ordering::SeqCst), 1);
        assert_eq!(transport.requests().len(), 11);
    }

    #[tokio::test]
    async fn failed_refresh_returns_unauthorized_and_calls_on_auth_expired_once() {
        let transport = Arc::new(AuthCheckingTransport::new("tok_unreachable"));
        let provider = Arc::new(TestTokenProvider::new(Some("tok_expired"), 1));
        let refresher = Arc::new(DelayedRefresher {
            calls: AtomicUsize::new(0),
            result: None,
            delay: Duration::from_millis(25),
        });
        let expired_calls = Arc::new(AtomicUsize::new(0));
        let expired_counter = Arc::clone(&expired_calls);

        let client = Client::new("https://api.example.com", transport.clone())
            .with_token_provider(provider)
            .with_refresher(refresher.clone())
            .with_on_auth_expired(move || {
                expired_counter.fetch_add(1, Ordering::SeqCst);
            });

        let mut tasks = Vec::new();
        for _ in 0..4 {
            let c = client.clone();
            tasks.push(tokio::spawn(async move {
                c.get_json::<serde_json::Value>("/api/v1/accounts").await
            }));
        }

        for task in tasks {
            let err = task.await.unwrap().unwrap_err();
            assert_eq!(err, ApiError::Unauthorized);
        }

        assert_eq!(refresher.calls.load(Ordering::SeqCst), 1);
        assert_eq!(expired_calls.load(Ordering::SeqCst), 1);
        assert_eq!(transport.requests().len(), 4);
    }

    #[tokio::test]
    async fn refresher_error_returns_unauthorized_and_notifies_expired_once() {
        struct FailingRefresher(AtomicUsize);

        impl TokenRefresher for FailingRefresher {
            fn refresh<'a>(&'a self) -> BoxFuture<'a, Result<Option<String>, ApiError>> {
                self.0.fetch_add(1, Ordering::SeqCst);
                Box::pin(async { Err(ApiError::Transport("network down".to_string())) })
            }
        }

        let transport = Arc::new(AuthCheckingTransport::new("tok_unreachable"));
        let refresher = Arc::new(FailingRefresher(AtomicUsize::new(0)));
        let expired_calls = Arc::new(AtomicUsize::new(0));
        let expired_counter = Arc::clone(&expired_calls);

        let client = Client::new("https://api.example.com", transport)
            .with_static_token("tok_expired")
            .with_refresher(refresher.clone())
            .with_on_auth_expired(move || {
                expired_counter.fetch_add(1, Ordering::SeqCst);
            });

        let err = client
            .get_json::<serde_json::Value>("/api/v1/accounts")
            .await
            .unwrap_err();
        assert_eq!(err, ApiError::Unauthorized);
        assert_eq!(refresher.0.load(Ordering::SeqCst), 1);
        assert_eq!(expired_calls.load(Ordering::SeqCst), 1);
    }

    #[tokio::test]
    async fn retry_happens_at_most_once_if_server_still_returns_401() {
        let stub = Arc::new(StubTransport::new().with_sequence(
            HttpMethod::Get,
            "/api/v1/me",
            [
                HttpResponse::json(401, json!({ "errors": { "detail": "expired" } })),
                HttpResponse::json(401, json!({ "errors": { "detail": "still unauthorized" } })),
            ],
        ));
        let refresher = Arc::new(DelayedRefresher {
            calls: AtomicUsize::new(0),
            result: Some("tok_fresh".to_string()),
            delay: Duration::from_millis(1),
        });

        let account = Client::new("https://api.example.com", stub.clone())
            .with_static_token("tok_old")
            .with_refresher(refresher.clone())
            .for_account("acme");

        let err = account
            .get_json::<serde_json::Value>("/api/v1/me")
            .await
            .unwrap_err();
        assert_eq!(err, ApiError::Unauthorized);
        assert_eq!(refresher.calls.load(Ordering::SeqCst), 1);
        assert_eq!(stub.requests().len(), 2);
    }

    #[tokio::test]
    async fn identity_version_change_skips_stale_refresh_and_on_auth_expired() {
        struct IdentitySwitchingTransport {
            provider: Arc<TestTokenProvider>,
        }

        impl Transport for IdentitySwitchingTransport {
            fn send<'a>(
                &'a self,
                _request: HttpRequest,
            ) -> BoxFuture<'a, Result<HttpResponse, ApiError>> {
                self.provider.switch_identity(Some("tok_user_2"), 2);
                Box::pin(async {
                    Ok(HttpResponse::json(
                        401,
                        json!({ "errors": { "detail": "expired" } }),
                    ))
                })
            }
        }

        let provider = Arc::new(TestTokenProvider::new(Some("tok_user_1"), 1));
        let refresher = Arc::new(DelayedRefresher {
            calls: AtomicUsize::new(0),
            result: Some("should_not_be_called".to_string()),
            delay: Duration::from_millis(1),
        });
        let expired_calls = Arc::new(AtomicUsize::new(0));
        let expired_counter = Arc::clone(&expired_calls);

        let client = Client::new(
            "https://api.example.com",
            Arc::new(IdentitySwitchingTransport {
                provider: provider.clone(),
            }),
        )
        .with_token_provider(provider.clone())
        .with_refresher(refresher.clone())
        .with_on_auth_expired(move || {
            expired_counter.fetch_add(1, Ordering::SeqCst);
        });

        let err = client
            .get_json::<serde_json::Value>("/api/v1/accounts")
            .await
            .unwrap_err();
        assert_eq!(err, ApiError::Unauthorized);
        assert_eq!(refresher.calls.load(Ordering::SeqCst), 0);
        assert_eq!(expired_calls.load(Ordering::SeqCst), 0);
        assert_eq!(provider.access_token().as_deref(), Some("tok_user_2"));
    }
}
