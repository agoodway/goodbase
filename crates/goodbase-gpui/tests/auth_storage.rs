use std::collections::BTreeMap;
use std::fs;
use std::io;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use goodbase_client::{HttpMethod, SessionTokens, StubTransport};
use goodbase_gpui::ServerPolicy;
use goodbase_gpui::auth::{
    AuthError, AuthorizeUrlParams, CredentialStore, ExchangeCodeRequest, LoopbackCallbackServer,
    MemoryCredentialStore, PkcePair, RefreshTokensRequest, RevokeTokenRequest, TokenTypeHint,
    build_authorize_url, exchange_authorization_code, generate_state, open_system_browser,
    pkce_s256_challenge, refresh_session_tokens, resolve_initial_server,
    resolve_initial_server_allowing_localhost, revoke_token, validate_server_url,
    validate_server_url_allowing_localhost,
};
use goodbase_gpui::storage::{
    AccountPreferences, AppPreferences, LastActiveSession, SavedTab, SnapshotStore, StoragePaths,
    WORKSPACE_SNAPSHOT_VERSION, WorkspaceSnapshot, encode_account_scope_key, encode_fs_key,
    load_json_or_default, write_json_atomic,
};
use serde_json::json;
use tokio::net::TcpStream;
use tokio::sync::watch;
use url::{Url, form_urlencoded};

static TEMP_DIR_COUNTER: AtomicU64 = AtomicU64::new(0);

struct TempTestDir {
    path: PathBuf,
}

impl TempTestDir {
    fn new(label: &str) -> Self {
        let id = TEMP_DIR_COUNTER.fetch_add(1, Ordering::Relaxed);
        let path = std::env::temp_dir().join(format!(
            "goodbase-gpui-auth-storage-{label}-{}-{id}",
            std::process::id()
        ));
        let _ = fs::remove_dir_all(&path);
        fs::create_dir_all(&path).expect("create temp test dir");
        Self { path }
    }

    fn path(&self) -> &Path {
        &self.path
    }
}

impl Drop for TempTestDir {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.path);
    }
}

async fn send_raw_http(port: u16, request: &str) -> String {
    let stream = TcpStream::connect(("127.0.0.1", port))
        .await
        .expect("connect to loopback callback server");

    let req_bytes = request.as_bytes();
    let mut written = 0;
    while written < req_bytes.len() {
        stream.writable().await.expect("wait writable");
        match stream.try_write(&req_bytes[written..]) {
            Ok(n) => written += n,
            Err(err) if err.kind() == io::ErrorKind::WouldBlock => continue,
            Err(err) => panic!("write failed: {err}"),
        }
    }

    let mut response = Vec::new();
    let mut buf = [0u8; 1024];
    loop {
        stream.readable().await.expect("wait readable");
        match stream.try_read(&mut buf) {
            Ok(0) => break,
            Ok(n) => response.extend_from_slice(&buf[..n]),
            Err(err) if err.kind() == io::ErrorKind::WouldBlock => continue,
            Err(err) => panic!("read failed: {err}"),
        }
    }

    String::from_utf8(response).expect("UTF-8 HTTP response")
}

fn block_on_without_tokio<F: std::future::Future>(future: F) -> F::Output {
    struct ThreadWaker(std::thread::Thread);

    impl std::task::Wake for ThreadWaker {
        fn wake(self: Arc<Self>) {
            self.0.unpark();
        }

        fn wake_by_ref(self: &Arc<Self>) {
            self.0.unpark();
        }
    }

    let waker = std::task::Waker::from(Arc::new(ThreadWaker(std::thread::current())));
    let mut cx = std::task::Context::from_waker(&waker);
    let mut future = std::pin::pin!(future);
    loop {
        match future.as_mut().poll(&mut cx) {
            std::task::Poll::Ready(output) => return output,
            std::task::Poll::Pending => std::thread::park(),
        }
    }
}

#[test]
fn server_url_validation_normalizes_valid_hosts_and_rejects_unsafe_inputs() {
    let bare = validate_server_url("studio.example.com").expect("bare host");
    assert_eq!(bare.origin, "https://studio.example.com");
    assert_eq!(bare.api_resource_url(), "https://studio.example.com/api/v1");

    let normalized =
        validate_server_url("HTTPS://Studio.Example.COM:443/").expect("normalized https");
    assert_eq!(normalized.origin, "https://studio.example.com");

    let custom_port =
        validate_server_url("https://studio.example.com:8443/").expect("custom https port");
    assert_eq!(custom_port.origin, "https://studio.example.com:8443");

    let bare_port = validate_server_url("studio.example.com:8443").expect("bare host with port");
    assert_eq!(bare_port.origin, "https://studio.example.com:8443");

    let https_localhost =
        validate_server_url("https://localhost:4443").expect("https localhost is allowed");
    assert_eq!(https_localhost.origin, "https://localhost:4443");

    for rejected in [
        "",
        "   ",
        " https://studio.example.com",
        "https://studio.example.com ",
        "studio example.com",
        "http://studio.example.com",
        "http://localhost:4000",
        "http://127.0.0.1:4000",
        "ftp://studio.example.com",
        "https://user:pass@studio.example.com",
        "https://user@studio.example.com",
        "https://@studio.example.com",
        "https://studio.example.com?foo=bar",
        "https://studio.example.com?",
        "https://studio.example.com#section",
        "https://studio.example.com#",
        "https://studio.example.com/api",
        "studio.example.com/api",
        "https://studio.example.com//",
        "/studio.example.com",
        "//studio.example.com",
        "https://.example.com",
        "https://example.com.",
        "https://example..com",
        "https://-bad.example.com",
        "https://bad-.example.com",
        "https://bad_host.example.com",
        "notahost",
        "https://studio.example.com:0",
    ] {
        match validate_server_url(rejected) {
            Err(AuthError::InvalidServerUrl(_)) => {}
            other => panic!("expected '{rejected}' to be rejected, got {other:?}"),
        }
    }

    assert!(matches!(
        open_system_browser("file:///etc/passwd"),
        Err(AuthError::BrowserLaunch(_))
    ));
    assert!(matches!(
        open_system_browser("javascript:alert(1)"),
        Err(AuthError::BrowserLaunch(_))
    ));
}

#[test]
fn server_url_validation_localhost_helper_allows_dev_loopback_only() {
    let localhost = validate_server_url_allowing_localhost("http://localhost:4000/")
        .expect("http localhost dev server");
    assert_eq!(localhost.origin, "http://localhost:4000");

    let loopback_v4 = validate_server_url_allowing_localhost("http://127.0.0.1:4000")
        .expect("http 127.0.0.1 dev server");
    assert_eq!(loopback_v4.origin, "http://127.0.0.1:4000");

    let loopback_v6 =
        validate_server_url_allowing_localhost("http://[::1]:4000").expect("http [::1] dev server");
    assert_eq!(loopback_v6.origin, "http://[::1]:4000");

    assert!(validate_server_url_allowing_localhost("http://studio.example.com").is_err());
    assert!(validate_server_url_allowing_localhost("http://192.168.1.5:4000").is_err());
    assert!(validate_server_url_allowing_localhost("http://localhost:4000/app").is_err());
}

#[test]
fn resolve_initial_server_respects_policy_variants() {
    let fixed = ServerPolicy::fixed("studio.example.com/");
    let resolved = resolve_initial_server(&fixed, Some("https://other.example.com"))
        .expect("fixed policy resolves");
    assert_eq!(resolved.origin, "https://studio.example.com");

    let configurable = ServerPolicy::configurable("https://default.example.com");
    assert_eq!(
        resolve_initial_server(&configurable, Some("custom.example.com"))
            .expect("uses saved server")
            .origin,
        "https://custom.example.com"
    );
    assert_eq!(
        resolve_initial_server(&configurable, Some("http://insecure.example.com"))
            .expect("falls back to default when saved is invalid")
            .origin,
        "https://default.example.com"
    );
    assert_eq!(
        resolve_initial_server(&configurable, None)
            .expect("falls back to default when none saved")
            .origin,
        "https://default.example.com"
    );

    assert!(resolve_initial_server(&ServerPolicy::AskOnLaunch, None).is_none());
    assert_eq!(
        resolve_initial_server(&ServerPolicy::AskOnLaunch, Some("team.example.com"))
            .expect("ask-on-launch reuses valid saved server")
            .origin,
        "https://team.example.com"
    );

    let local_policy = ServerPolicy::fixed("http://localhost:4000");
    assert!(resolve_initial_server(&local_policy, None).is_none());
    assert_eq!(
        resolve_initial_server_allowing_localhost(&local_policy, None)
            .expect("dev localhost policy")
            .origin,
        "http://localhost:4000"
    );
}

#[test]
fn pkce_s256_matches_rfc_7636_appendix_b_vector_and_builds_authorize_url() {
    // RFC 7636 Appendix B test vector.
    let rfc_octets: [u8; 32] = [
        116, 24, 223, 180, 151, 153, 224, 37, 79, 250, 96, 125, 216, 173, 187, 186, 22, 212, 37,
        77, 105, 214, 191, 240, 91, 88, 5, 88, 83, 132, 141, 121,
    ];
    let pair = PkcePair::from_verifier_bytes(&rfc_octets);
    assert_eq!(pair.verifier, "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk");
    assert_eq!(
        pair.challenge,
        "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM"
    );
    assert_eq!(
        pkce_s256_challenge(&pair.verifier),
        "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM"
    );

    let generated = PkcePair::generate();
    assert_eq!(generated.verifier.len(), 43);
    assert_eq!(generated.challenge.len(), 43);
    assert_eq!(
        pkce_s256_challenge(&generated.verifier),
        generated.challenge
    );

    let debug_output = format!("{generated:?}");
    assert!(!debug_output.contains(&generated.verifier));

    let state = generate_state();
    assert_eq!(state.len(), 32);

    let authorize_url = build_authorize_url(&AuthorizeUrlParams {
        server_origin: "https://studio.example.com/",
        client_id: "goodbase_desktop",
        redirect_uri: "http://127.0.0.1:49152/callback",
        scope: "api:read api:write",
        state: &state,
        code_challenge: &pair.challenge,
        resource: None,
    })
    .expect("build authorize url");

    let parsed = Url::parse(&authorize_url).expect("parse authorize url");
    assert_eq!(parsed.scheme(), "https");
    assert_eq!(parsed.host_str(), Some("studio.example.com"));
    assert_eq!(parsed.path(), "/oauth/authorize");

    let query: BTreeMap<String, String> = parsed.query_pairs().into_owned().collect();
    assert_eq!(query.get("response_type").map(String::as_str), Some("code"));
    assert_eq!(
        query.get("client_id").map(String::as_str),
        Some("goodbase_desktop")
    );
    assert_eq!(
        query.get("redirect_uri").map(String::as_str),
        Some("http://127.0.0.1:49152/callback")
    );
    assert_eq!(
        query.get("scope").map(String::as_str),
        Some("api:read api:write")
    );
    assert_eq!(query.get("state"), Some(&state));
    assert_eq!(query.get("code_challenge"), Some(&pair.challenge));
    assert_eq!(
        query.get("code_challenge_method").map(String::as_str),
        Some("S256")
    );
    assert_eq!(
        query.get("resource").map(String::as_str),
        Some("https://studio.example.com/api/v1")
    );
}

#[test]
fn loopback_callback_server_binds_and_waits_without_ambient_tokio_runtime() {
    assert!(tokio::runtime::Handle::try_current().is_err());

    let server = block_on_without_tokio(LoopbackCallbackServer::bind())
        .expect("bind loopback server without ambient Tokio runtime");
    assert_ne!(server.port(), 0);

    let (_cancel_tx, cancel_rx) = watch::channel(false);
    let err = block_on_without_tokio(server.wait_for_callback(
        "state_no_ambient_rt",
        "https://studio.example.com",
        Duration::from_millis(25),
        cancel_rx,
    ))
    .unwrap_err();
    assert_eq!(err, AuthError::TimedOut);
}

#[tokio::test]
async fn loopback_callback_server_accepts_valid_callback_and_ignores_favicon() {
    let server = LoopbackCallbackServer::bind()
        .await
        .expect("bind loopback server");
    let port = server.port();
    assert_ne!(port, 0);
    assert_eq!(
        server.redirect_uri(),
        format!("http://127.0.0.1:{port}/callback")
    );

    let expected_state = "state_abc_123";
    let expected_issuer = "https://studio.example.com/";
    let (_cancel_tx, cancel_rx) = watch::channel(false);

    let waiter = tokio::spawn(async move {
        server
            .wait_for_callback(
                expected_state,
                expected_issuer,
                Duration::from_secs(5),
                cancel_rx,
            )
            .await
    });

    let favicon_response =
        send_raw_http(port, "GET /favicon.ico HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n").await;
    assert!(favicon_response.starts_with("HTTP/1.1 404 Not Found\r\n"));

    let callback_response = send_raw_http(
        port,
        "GET /callback?code=auth_code_42&state=state_abc_123&iss=https%3A%2F%2Fstudio.example.com HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n",
    )
    .await;
    assert!(callback_response.starts_with("HTTP/1.1 200 OK\r\n"));
    assert!(callback_response.contains("You can return to Goodbase now"));

    let callback = waiter
        .await
        .expect("join waiter")
        .expect("valid authorization callback");
    assert_eq!(callback.code, "auth_code_42");
    assert_eq!(callback.state, expected_state);
}

#[tokio::test]
async fn loopback_callback_server_ignores_unauthenticated_requests_and_validates_issuer() {
    let expected_issuer = "https://studio.example.com";

    let server = LoopbackCallbackServer::bind()
        .await
        .expect("bind loopback server");
    let port = server.port();
    let (_cancel_tx, cancel_rx) = watch::channel(false);

    let waiter = tokio::spawn(async move {
        server
            .wait_for_callback(
                "expected_state",
                expected_issuer,
                Duration::from_secs(5),
                cancel_rx,
            )
            .await
    });

    let spoofed_err = send_raw_http(
        port,
        "GET /callback?error=access_denied&error_description=spoofed HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n",
    )
    .await;
    assert!(spoofed_err.starts_with("HTTP/1.1 400 Bad Request\r\n"));

    let wrong_state = send_raw_http(
        port,
        "GET /callback?code=evil_code&state=wrong_state&iss=https%3A%2F%2Fstudio.example.com HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n",
    )
    .await;
    assert!(wrong_state.starts_with("HTTP/1.1 400 Bad Request\r\n"));

    let valid_response = send_raw_http(
        port,
        "GET /callback?code=auth_code_legit&state=expected_state&iss=https%3A%2F%2Fstudio.example.com HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n",
    )
    .await;
    assert!(valid_response.starts_with("HTTP/1.1 200 OK\r\n"));

    let callback = waiter
        .await
        .expect("join waiter")
        .expect("subsequent legitimate callback succeeds");
    assert_eq!(callback.code, "auth_code_legit");
    assert_eq!(callback.state, "expected_state");

    let missing_iss_server = LoopbackCallbackServer::bind()
        .await
        .expect("bind missing-iss server");
    let missing_iss_port = missing_iss_server.port();
    let (_cancel_tx_missing, cancel_rx_missing) = watch::channel(false);
    let missing_iss_waiter = tokio::spawn(async move {
        missing_iss_server
            .wait_for_callback(
                "expected_state",
                expected_issuer,
                Duration::from_secs(5),
                cancel_rx_missing,
            )
            .await
    });

    let missing_iss_resp = send_raw_http(
        missing_iss_port,
        "GET /callback?code=auth_code_42&state=expected_state HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n",
    )
    .await;
    assert!(missing_iss_resp.starts_with("HTTP/1.1 400 Bad Request\r\n"));
    assert_eq!(
        missing_iss_waiter
            .await
            .expect("join missing-iss waiter")
            .unwrap_err(),
        AuthError::MissingIssuer
    );

    let wrong_iss_server = LoopbackCallbackServer::bind()
        .await
        .expect("bind wrong-iss server");
    let wrong_iss_port = wrong_iss_server.port();
    let (_cancel_tx_wrong, cancel_rx_wrong) = watch::channel(false);
    let wrong_iss_waiter = tokio::spawn(async move {
        wrong_iss_server
            .wait_for_callback(
                "expected_state",
                expected_issuer,
                Duration::from_secs(5),
                cancel_rx_wrong,
            )
            .await
    });

    let wrong_iss_resp = send_raw_http(
        wrong_iss_port,
        "GET /callback?code=auth_code_42&state=expected_state&iss=https%3A%2F%2Fevil.example.com HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n",
    )
    .await;
    assert!(wrong_iss_resp.starts_with("HTTP/1.1 400 Bad Request\r\n"));
    assert_eq!(
        wrong_iss_waiter
            .await
            .expect("join wrong-iss waiter")
            .unwrap_err(),
        AuthError::IssuerMismatch {
            expected: "https://studio.example.com".to_string(),
            actual: "https://evil.example.com".to_string(),
        }
    );

    let err_server = LoopbackCallbackServer::bind()
        .await
        .expect("bind oauth error server");
    let err_port = err_server.port();
    let (_cancel_tx_err, cancel_rx_err) = watch::channel(false);
    let err_waiter = tokio::spawn(async move {
        err_server
            .wait_for_callback(
                "expected_state",
                expected_issuer,
                Duration::from_secs(5),
                cancel_rx_err,
            )
            .await
    });

    let err_response = send_raw_http(
        err_port,
        "GET /callback?error=access_denied&error_description=User+cancelled&state=expected_state&iss=https%3A%2F%2Fstudio.example.com HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n",
    )
    .await;
    assert!(err_response.starts_with("HTTP/1.1 400 Bad Request\r\n"));
    assert_eq!(
        err_waiter.await.expect("join err waiter").unwrap_err(),
        AuthError::OAuthCallback {
            error: "access_denied".to_string(),
            description: Some("User cancelled".to_string()),
        }
    );
}

#[tokio::test]
async fn loopback_callback_server_supports_timeout_and_cancellation() {
    let timeout_server = LoopbackCallbackServer::bind()
        .await
        .expect("bind timeout server");
    let (_cancel_tx, cancel_rx) = watch::channel(false);
    let timeout_err = timeout_server
        .wait_for_callback(
            "state_timeout",
            "https://studio.example.com",
            Duration::from_millis(30),
            cancel_rx,
        )
        .await
        .unwrap_err();
    assert_eq!(timeout_err, AuthError::TimedOut);

    let cancel_server = LoopbackCallbackServer::bind()
        .await
        .expect("bind cancel server");
    let (cancel_tx, cancel_rx) = watch::channel(false);
    let waiter = tokio::spawn(async move {
        cancel_server
            .wait_for_callback(
                "state_cancel",
                "https://studio.example.com",
                Duration::from_secs(10),
                cancel_rx,
            )
            .await
    });

    tokio::time::sleep(Duration::from_millis(15)).await;
    cancel_tx.send(true).expect("send cancellation");

    let cancel_err = waiter.await.expect("join cancel waiter").unwrap_err();
    assert_eq!(cancel_err, AuthError::Cancelled);
}

#[tokio::test]
async fn token_exchange_refresh_rotation_and_revocation_via_stub_transport() {
    let transport = StubTransport::new().with_json(
        HttpMethod::Post,
        "/oauth/token",
        json!({
            "access_token": "acc_token_1",
            "token_type": "Bearer",
            "expires_in": 3600,
            "refresh_token": "ref_token_1"
        }),
    );

    let tokens = exchange_authorization_code(
        &transport,
        &ExchangeCodeRequest {
            server_origin: "https://studio.example.com/",
            client_id: "goodbase_desktop",
            redirect_uri: "http://127.0.0.1:49152/callback",
            code: "code_123",
            code_verifier: "verifier_xyz",
            resource: None,
        },
    )
    .await
    .expect("exchange authorization code");

    assert_eq!(tokens.access_token, "acc_token_1");
    assert_eq!(tokens.refresh_token.as_deref(), Some("ref_token_1"));
    assert!(
        tokens
            .expires_at
            .as_deref()
            .is_some_and(|ts| ts.ends_with('Z') && ts.contains('T'))
    );

    let exchange_req = &transport.requests()[0];
    assert_eq!(exchange_req.method, HttpMethod::Post);
    assert_eq!(exchange_req.path, "/oauth/token");
    let exchange_form: BTreeMap<String, String> =
        form_urlencoded::parse(exchange_req.body.as_deref().unwrap_or_default())
            .into_owned()
            .collect();
    assert_eq!(
        exchange_form.get("grant_type").map(String::as_str),
        Some("authorization_code")
    );
    assert_eq!(
        exchange_form.get("client_id").map(String::as_str),
        Some("goodbase_desktop")
    );
    assert_eq!(
        exchange_form.get("redirect_uri").map(String::as_str),
        Some("http://127.0.0.1:49152/callback")
    );
    assert_eq!(
        exchange_form.get("code").map(String::as_str),
        Some("code_123")
    );
    assert_eq!(
        exchange_form.get("code_verifier").map(String::as_str),
        Some("verifier_xyz")
    );
    assert_eq!(
        exchange_form.get("resource").map(String::as_str),
        Some("https://studio.example.com/api/v1")
    );

    transport.stub_json(
        HttpMethod::Post,
        "/oauth/token",
        json!({
            "access_token": "acc_token_2",
            "token_type": "Bearer",
            "expires_at": "2026-12-14T20:00:00Z",
            "refresh_token": "ref_token_2"
        }),
    );

    let rotated = refresh_session_tokens(
        &transport,
        &RefreshTokensRequest {
            server_origin: "https://studio.example.com",
            client_id: "goodbase_desktop",
            refresh_token: "ref_token_1",
            resource: None,
        },
    )
    .await
    .expect("refresh session tokens");

    assert_eq!(rotated.access_token, "acc_token_2");
    assert_eq!(rotated.refresh_token.as_deref(), Some("ref_token_2"));
    assert_eq!(rotated.expires_at.as_deref(), Some("2026-12-14T20:00:00Z"));

    let refresh_req = &transport.requests()[1];
    let refresh_form: BTreeMap<String, String> =
        form_urlencoded::parse(refresh_req.body.as_deref().unwrap_or_default())
            .into_owned()
            .collect();
    assert_eq!(
        refresh_form.get("grant_type").map(String::as_str),
        Some("refresh_token")
    );
    assert_eq!(
        refresh_form.get("refresh_token").map(String::as_str),
        Some("ref_token_1")
    );
    assert_eq!(
        refresh_form.get("resource").map(String::as_str),
        Some("https://studio.example.com/api/v1")
    );

    transport.stub_status(HttpMethod::Post, "/oauth/revoke", 200, b"");
    revoke_token(
        &transport,
        &RevokeTokenRequest {
            client_id: "goodbase_desktop",
            token: "ref_token_2",
            token_type_hint: Some(TokenTypeHint::RefreshToken),
        },
    )
    .await
    .expect("revoke token");

    let revoke_req = &transport.requests()[2];
    assert_eq!(revoke_req.path, "/oauth/revoke");
    let revoke_form: BTreeMap<String, String> =
        form_urlencoded::parse(revoke_req.body.as_deref().unwrap_or_default())
            .into_owned()
            .collect();
    assert_eq!(
        revoke_form.get("token").map(String::as_str),
        Some("ref_token_2")
    );
    assert_eq!(
        revoke_form.get("token_type_hint").map(String::as_str),
        Some("refresh_token")
    );
}

#[test]
fn memory_credential_store_saves_loads_normalizes_and_clears_without_leaking_secrets() {
    let store = MemoryCredentialStore::new();
    let origin = "https://studio.example.com";
    assert_eq!(store.load(origin).expect("load empty"), None);

    let tokens = SessionTokens {
        access_token: "super_secret_access_token".to_string(),
        refresh_token: Some("super_secret_refresh_token".to_string()),
        expires_at: Some("2026-12-14T21:00:00Z".to_string()),
    };

    store
        .save("https://studio.example.com/", &tokens)
        .expect("save");
    assert_eq!(store.load(origin).expect("load saved"), Some(tokens));

    let debug_text = format!("{store:?}");
    assert!(!debug_text.contains("super_secret_access_token"));
    assert!(!debug_text.contains("super_secret_refresh_token"));

    store.clear(origin).expect("clear");
    assert_eq!(store.load(origin).expect("load after clear"), None);
}

#[test]
fn atomic_preferences_persist_notify_and_recover_from_corrupt_json() {
    let dir = TempTestDir::new("prefs");
    let paths = StoragePaths::in_dir(dir.path());
    let app_prefs_path = paths.app_preferences_path();

    let prefs = AppPreferences::open(&app_prefs_path);
    assert_eq!(prefs.version(), 0);
    assert_eq!(prefs.path(), Some(app_prefs_path.as_path()));

    let events: Arc<Mutex<Vec<(String, u64)>>> = Arc::new(Mutex::new(Vec::new()));
    let events_for_cb = Arc::clone(&events);
    let prefs_for_cb = prefs.clone();
    let sub_id = prefs.subscribe(move |key, version| {
        let _ = prefs_for_cb.get::<serde_json::Value>(key);
        events_for_cb
            .lock()
            .expect("events lock")
            .push((key.to_string(), version));
    });

    prefs.set("theme", "dark").expect("set theme");
    prefs.set("sidebar_width", 260u32).expect("set width");
    assert_eq!(prefs.version(), 2);
    assert!(prefs.unsubscribe(sub_id));
    prefs.set("compact", true).expect("set compact");
    assert_eq!(prefs.version(), 3);

    assert_eq!(
        *events.lock().expect("events lock"),
        vec![("theme".to_string(), 1), ("sidebar_width".to_string(), 2)]
    );

    let entries: Vec<String> = fs::read_dir(paths.config_dir())
        .expect("read config dir")
        .map(|entry| {
            entry
                .expect("dir entry")
                .file_name()
                .to_string_lossy()
                .into_owned()
        })
        .collect();
    assert_eq!(entries, vec!["app_preferences.json".to_string()]);

    let reopened = AppPreferences::open(&app_prefs_path);
    assert_eq!(
        reopened.get::<String>("theme").unwrap().as_deref(),
        Some("dark")
    );
    assert_eq!(reopened.get::<u32>("sidebar_width").unwrap(), Some(260));
    assert_eq!(reopened.get::<bool>("compact").unwrap(), Some(true));

    let acct_path = paths.account_preferences_path("https://studio.example.com", "usr_1", "acme");
    let acct_prefs = AccountPreferences::open(&acct_path);
    acct_prefs.set("layout", "workspace").expect("set layout");
    let acct_reopened = AccountPreferences::open(&acct_path);
    assert_eq!(
        acct_reopened.get::<String>("layout").unwrap().as_deref(),
        Some("workspace")
    );

    let corrupt_path = dir.path().join("corrupt.json");
    fs::write(&corrupt_path, b"{not valid json!!!").expect("write corrupt json");
    let loaded: BTreeMap<String, String> = load_json_or_default(&corrupt_path);
    assert!(loaded.is_empty());

    let corrupt_prefs = AppPreferences::open(&corrupt_path);
    assert_eq!(corrupt_prefs.get::<String>("theme").unwrap(), None);

    let missing_map: BTreeMap<String, String> =
        load_json_or_default(&dir.path().join("does_not_exist.json"));
    assert!(missing_map.is_empty());

    let direct_path = dir.path().join("nested/direct.json");
    write_json_atomic(&direct_path, &json!({ "ok": true })).expect("atomic write");
    let direct_loaded: serde_json::Value = load_json_or_default(&direct_path);
    assert_eq!(direct_loaded, json!({ "ok": true }));
}

#[test]
fn snapshot_store_round_trip_schema_version_check_and_path_traversal_safety() {
    let dir = TempTestDir::new("snapshots");
    let paths = StoragePaths::in_dir(dir.path());
    let store = SnapshotStore::new(paths.clone());

    let origin = "https://studio.example.com:8443";
    let user_id = "usr_42";
    let account_slug = "acme-corp";

    let snapshot = WorkspaceSnapshot::new(vec![
        SavedTab {
            route_key: "files".to_string(),
            params: json!({ "folder": "root" }),
        },
        SavedTab {
            route_key: "issue".to_string(),
            params: json!({ "id": "iss_7" }),
        },
    ]);
    assert_eq!(snapshot.version, WORKSPACE_SNAPSHOT_VERSION);

    store
        .save_workspace_snapshot(origin, user_id, account_slug, &snapshot)
        .expect("save workspace snapshot");
    let loaded = store
        .load_workspace_snapshot(origin, user_id, account_slug)
        .expect("load workspace snapshot");
    assert_eq!(loaded, snapshot);

    let wrong_version = WorkspaceSnapshot {
        version: WORKSPACE_SNAPSHOT_VERSION + 99,
        kept_tabs: snapshot.kept_tabs.clone(),
    };
    store
        .save_workspace_snapshot(origin, user_id, account_slug, &wrong_version)
        .expect("save incompatible version");
    assert_eq!(
        store.load_workspace_snapshot(origin, user_id, account_slug),
        None
    );

    let snap_path = paths.workspace_snapshot_path(origin, user_id, account_slug);
    fs::write(&snap_path, b"corrupt-snapshot").expect("corrupt snapshot");
    assert_eq!(
        store.load_workspace_snapshot(origin, user_id, account_slug),
        None
    );

    let session = LastActiveSession {
        server_origin: origin.to_string(),
        user_id: user_id.to_string(),
        account_slug: account_slug.to_string(),
    };
    store
        .save_last_active_session(&session)
        .expect("save last active session");
    assert_eq!(store.load_last_active_session(), Some(session));
    store
        .clear_last_active_session()
        .expect("clear last active session");
    assert_eq!(store.load_last_active_session(), None);

    let hostile_key = encode_fs_key("../../etc/passwd:evil\\path");
    assert!(!hostile_key.contains(".."));
    assert!(!hostile_key.contains('/'));
    assert!(!hostile_key.contains('\\'));
    assert!(!hostile_key.contains(':'));

    let hostile_scope = encode_account_scope_key(
        "https://evil.example.com:8443/../../",
        "../usr:1",
        "../../etc/shadow",
    );
    assert!(!hostile_scope.contains(".."));
    assert!(!hostile_scope.contains('/'));
    assert!(!hostile_scope.contains('\\'));
    assert!(!hostile_scope.contains(':'));

    let hostile_path = paths.workspace_snapshot_path(
        "https://evil.example.com:8443/../../",
        "../usr:1",
        "../../etc/shadow",
    );
    assert_eq!(
        hostile_path.parent(),
        Some(paths.data_dir().join("snapshots").as_path())
    );

    assert_ne!(
        encode_account_scope_key("https://a.example.com", "u_1", "acme"),
        encode_account_scope_key("https://a.example.com", "u", "1_acme")
    );
}
