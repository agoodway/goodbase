extern crate gpui_kit as gpui;

use std::collections::VecDeque;
use std::hash::{Hash, Hasher};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use futures_util::{SinkExt, StreamExt};
use goodbase_client::{AccountClient, ApiError, BoxFuture, Client, StubTransport};
use goodbase_gpui::prelude::*;
use goodbase_gpui::queries::{
    DEFAULT_INVALIDATION_BATCH_WINDOW, DEFAULT_STALE_TIME, MAX_IDLE_CACHE_ENTRIES,
    MAX_INVALIDATED_HISTORY, should_retry_error,
};
use goodbase_gpui::realtime::{
    ApiSocketConfig, CustomChannelEvent, DEFAULT_MAX_NOTIFICATION_ACCOUNTS, DEFAULT_SOCKET_PATH,
    FrameError, InvalidationPayloadCheck, NotificationPushEvent, PhoenixEvent, PhoenixFrame,
    RECONNECT_BACKOFF_STEPS, RealtimeError, RealtimeHub, ReplyStatus, SocketStatus,
    invalidation_topic, parse_invalidation_topic, parse_notification_topic, reconnect_delay,
    to_websocket_url, to_websocket_url_with_token, validate_invalidation_payload,
};
use gpui_kit::{
    AppContext as _, Context, IntoElement, ParentElement as _, Render, TestAppContext, Window, div,
};
use serde_json::json;
use tokio::net::TcpListener;
use tokio::sync::oneshot;
use tokio_tungstenite::accept_async;
use tokio_tungstenite::tungstenite::Message;

fn test_account_client() -> AccountClient {
    Client::new("https://app.goodbase.test", Arc::new(StubTransport::new())).for_account("acme")
}

#[test]
fn websocket_url_matches_goodbase_socket_contract() {
    assert_eq!(
        to_websocket_url("https://app.goodbase.test", "").unwrap(),
        format!("wss://app.goodbase.test{DEFAULT_SOCKET_PATH}?vsn=2.0.0")
    );
    assert_eq!(
        to_websocket_url("http://localhost:4000/", "/api/v1/socket/websocket").unwrap(),
        "ws://localhost:4000/api/v1/socket/websocket?vsn=2.0.0"
    );
    assert_eq!(
        to_websocket_url(
            "https://example.com/nested/?old=1#frag",
            "/api/v1/socket/websocket"
        )
        .unwrap(),
        "wss://example.com/nested/api/v1/socket/websocket?vsn=2.0.0"
    );
    assert_eq!(
        to_websocket_url_with_token("https://app.goodbase.test", "", "tok+1/2").unwrap(),
        "wss://app.goodbase.test/api/v1/socket/websocket?token=tok%2B1%2F2&vsn=2.0.0"
    );

    assert!(to_websocket_url("ftp://app.goodbase.test", "").is_err());
    assert!(to_websocket_url_with_token("https://app.goodbase.test", "", "   ").is_err());
}

#[test]
fn reconnect_backoff_matches_socket_ts_schedule() {
    assert_eq!(
        RECONNECT_BACKOFF_STEPS,
        [
            Duration::from_secs(1),
            Duration::from_secs(2),
            Duration::from_secs(5),
            Duration::from_secs(10),
        ]
    );
    assert_eq!(reconnect_delay(1), Duration::from_secs(1));
    assert_eq!(reconnect_delay(2), Duration::from_secs(2));
    assert_eq!(reconnect_delay(3), Duration::from_secs(5));
    assert_eq!(reconnect_delay(4), Duration::from_secs(10));
    assert_eq!(reconnect_delay(9), Duration::from_secs(10));
}

#[test]
fn phoenix_v2_frame_encode_and_decode_round_trips() {
    let frames = vec![
        PhoenixFrame::phx_join(
            "1",
            "2",
            "app:changes:acme:files",
            json!({ "v": 1, "account_id": "acc_1" }),
        ),
        PhoenixFrame::phx_leave(Some("1".to_string()), "3", "app:changes:acme:files"),
        PhoenixFrame::heartbeat("4"),
        PhoenixFrame::push(
            Some("1".to_string()),
            Some("2".to_string()),
            "app:changes:acme:files",
            PhoenixEvent::PhxReply,
            json!({ "status": "ok", "response": { "v": 1 } }),
        ),
        PhoenixFrame::push(
            Some("1".to_string()),
            None,
            "app:changes:acme:files",
            PhoenixEvent::Invalidate,
            json!({ "v": 1 }),
        ),
        PhoenixFrame::push(
            Some("1".to_string()),
            None,
            "app:changes:acme:files",
            PhoenixEvent::AccessRevoked,
            json!({ "v": 1 }),
        ),
        PhoenixFrame::push(
            Some("5".to_string()),
            None,
            "notifications:acme",
            PhoenixEvent::Notification,
            json!({ "id": "ntf_1", "unread_count": 3 }),
        ),
        PhoenixFrame::push(
            Some("5".to_string()),
            None,
            "notifications:acme",
            PhoenixEvent::NotificationsMarked,
            json!({ "selection": { "all": true }, "unread_count": 0 }),
        ),
        PhoenixFrame::push(
            Some("6".to_string()),
            None,
            "app:widgets:acme",
            PhoenixEvent::Custom("widget_updated".to_string()),
            json!({ "id": "w_1" }),
        ),
    ];

    for frame in frames {
        let encoded = frame.encode().expect("encode Phoenix v2 frame");
        let decoded = PhoenixFrame::decode(&encoded).expect("decode Phoenix v2 frame");
        assert_eq!(decoded, frame);
    }

    let reply_frame = PhoenixFrame::decode(
        r#"["1","2","app:changes:acme:files","phx_reply",{"status":"error","response":{"reason":"not_found"}}]"#,
    )
    .expect("decode reply");
    let reply = reply_frame.as_reply().expect("parsed reply");
    assert_eq!(reply.status, ReplyStatus::Error);
    assert_eq!(reply.error_reason(), Some("not_found"));

    assert!(matches!(
        PhoenixFrame::decode("not json"),
        Err(FrameError::InvalidJson(_))
    ));
    assert!(matches!(
        PhoenixFrame::decode(r#"{"not":"an array"}"#),
        Err(FrameError::InvalidShape(_))
    ));
    assert!(matches!(
        PhoenixFrame::decode(r#"["1","2","topic","event"]"#),
        Err(FrameError::InvalidShape(_))
    ));
    assert!(matches!(
        PhoenixFrame::decode(r#"[123,"2","topic","event",{}]"#),
        Err(FrameError::InvalidShape(_))
    ));
}

#[test]
fn invalidation_topic_and_payload_validation_match_contract() {
    assert_eq!(
        invalidation_topic("acme-corp", "file_records").unwrap(),
        "app:changes:acme-corp:file_records"
    );
    assert_eq!(
        parse_invalidation_topic("app:changes:acme-corp:file_records"),
        Some(("acme-corp", "file_records"))
    );
    assert!(invalidation_topic("BadSlug", "files").is_err());
    assert!(invalidation_topic("-acme", "files").is_err());
    assert!(invalidation_topic("acme--corp", "files").is_err());
    assert!(invalidation_topic("acme", "1bad").is_err());
    assert!(invalidation_topic("acme", "BadResource").is_err());
    assert_eq!(parse_invalidation_topic("app:changes:acme:a:b"), None);
    assert_eq!(parse_notification_topic("notifications:acme"), Some("acme"));
    assert_eq!(parse_notification_topic("notifications:Bad"), None);

    assert_eq!(
        validate_invalidation_payload(&json!({ "v": 1 })),
        InvalidationPayloadCheck::Valid
    );
    assert_eq!(
        validate_invalidation_payload(&json!({ "v": 2 })),
        InvalidationPayloadCheck::UnsupportedVersion
    );
    assert_eq!(
        validate_invalidation_payload(&json!({ "v": "1" })),
        InvalidationPayloadCheck::UnsupportedVersion
    );
    assert_eq!(
        validate_invalidation_payload(&json!({ "v": 1, "extra": true })),
        InvalidationPayloadCheck::Malformed
    );
    assert_eq!(
        validate_invalidation_payload(&json!({})),
        InvalidationPayloadCheck::Malformed
    );
    assert_eq!(
        validate_invalidation_payload(&json!(null)),
        InvalidationPayloadCheck::Malformed
    );
}

#[test]
fn invalidation_channel_handles_join_invalidate_and_terminal_revocation() {
    let hub = RealtimeHub::in_memory();
    let account = hub.account("acme", "acc_acme");
    let events: Arc<Mutex<Vec<InvalidationEvent>>> = Arc::new(Mutex::new(Vec::new()));
    let events_ref = Arc::clone(&events);
    let _sub = account.on_invalidation(move |event| {
        events_ref.lock().unwrap().push(event.clone());
    });

    let join = account.watch_resource("files").expect("join files");
    assert_eq!(join.topic, "app:changes:acme:files");
    assert_eq!(join.event, PhoenixEvent::PhxJoin);
    assert_eq!(join.payload, json!({ "v": 1, "account_id": "acc_acme" }));
    assert_eq!(account.resource_status("files"), RealtimeStatus::Joining);
    assert!(matches!(
        hub.subscribe_invalidation("acme", "acc_other", "files"),
        Err(RealtimeError::ConflictingAccountBinding { .. })
    ));

    let out = hub.inject_frame(PhoenixFrame::push(
        join.join_ref.clone(),
        join.msg_ref.clone(),
        "app:changes:acme:files",
        PhoenixEvent::PhxReply,
        json!({ "status": "ok", "response": { "v": 1 } }),
    ));
    assert!(out.is_empty());
    assert_eq!(account.resource_status("files"), RealtimeStatus::Live);
    assert_eq!(account.status(), RealtimeStatus::Live);

    hub.inject_frame(PhoenixFrame::push(
        join.join_ref.clone(),
        None,
        "app:changes:acme:files",
        PhoenixEvent::Invalidate,
        json!({ "v": 1 }),
    ));

    let leaves = hub.inject_frame(PhoenixFrame::push(
        join.join_ref.clone(),
        None,
        "app:changes:acme:files",
        PhoenixEvent::AccessRevoked,
        json!({ "v": 1 }),
    ));
    assert_eq!(leaves.len(), 1);
    assert_eq!(leaves[0].event, PhoenixEvent::PhxLeave);
    assert_eq!(account.resource_status("files"), RealtimeStatus::Denied);
    assert!(hub.is_invalidation_stopped("acme", "files"));

    hub.inject_frame(PhoenixFrame::push(
        join.join_ref.clone(),
        None,
        "app:changes:acme:files",
        PhoenixEvent::Invalidate,
        json!({ "v": 1 }),
    ));

    let join_orders = account.watch_resource("orders").expect("join orders");
    let leaves_orders = hub.inject_frame(PhoenixFrame::push(
        join_orders.join_ref.clone(),
        join_orders.msg_ref.clone(),
        "app:changes:acme:orders",
        PhoenixEvent::PhxReply,
        json!({ "status": "error", "response": { "reason": "not_found" } }),
    ));
    assert_eq!(leaves_orders.len(), 1);
    assert!(hub.is_invalidation_stopped("acme", "orders"));

    let join_billing = account.watch_resource("billing").expect("join billing");
    let leaves_billing = hub.inject_frame(PhoenixFrame::push(
        join_billing.join_ref.clone(),
        join_billing.msg_ref.clone(),
        "app:changes:acme:billing",
        PhoenixEvent::PhxReply,
        json!({ "status": "error", "response": { "reason": "insufficient_scope" } }),
    ));
    assert_eq!(leaves_billing.len(), 1);
    assert!(hub.is_invalidation_stopped("acme", "billing"));

    let recorded = events.lock().unwrap().clone();
    assert_eq!(
        recorded,
        vec![
            InvalidationEvent::Invalidate {
                resource: "files".to_string(),
            },
            InvalidationEvent::Invalidate {
                resource: "files".to_string(),
            },
            InvalidationEvent::AccessRevoked {
                resource: "files".to_string(),
            },
            InvalidationEvent::AccessRevoked {
                resource: "orders".to_string(),
            },
            InvalidationEvent::AccessRevoked {
                resource: "billing".to_string(),
            },
        ]
    );

    let _join_notes = account.watch_resource("notes").expect("join notes");
    hub.set_socket_status(SocketStatus::AuthError);
    assert_eq!(hub.socket_status(), SocketStatus::AuthError);
    assert!(hub.is_invalidation_stopped("acme", "notes"));
}

#[test]
fn notifications_channel_enforces_bounded_cap_and_emits_typed_events() {
    let hub = RealtimeHub::in_memory();
    assert_eq!(DEFAULT_MAX_NOTIFICATION_ACCOUNTS, 20);

    let received: Arc<Mutex<Vec<NotificationPushEvent>>> = Arc::new(Mutex::new(Vec::new()));
    let received_ref = Arc::clone(&received);
    let _sub = hub.on_notification(move |event| {
        received_ref.lock().unwrap().push(event.clone());
    });

    for idx in 0..DEFAULT_MAX_NOTIFICATION_ACCOUNTS {
        let slug = format!("acct-{idx}");
        let join = hub
            .subscribe_notifications(&slug)
            .expect("within notification cap");
        assert_eq!(join.topic, format!("notifications:{slug}"));
    }
    assert_eq!(
        hub.notification_accounts().len(),
        DEFAULT_MAX_NOTIFICATION_ACCOUNTS
    );

    assert!(hub.subscribe_notifications("acct-0").is_ok());

    assert_eq!(
        hub.subscribe_notifications("acct-overflow"),
        Err(RealtimeError::NotificationAccountLimitReached {
            limit: DEFAULT_MAX_NOTIFICATION_ACCOUNTS,
        })
    );

    assert!(hub.unsubscribe_notifications("acct-0").is_some());
    assert!(hub.subscribe_notifications("acct-overflow").is_ok());
    assert_eq!(
        hub.notification_accounts().len(),
        DEFAULT_MAX_NOTIFICATION_ACCOUNTS
    );

    assert_eq!(hub.notification_status("acct-1"), RealtimeStatus::Joining);
    hub.inject_frame(PhoenixFrame::push(
        None,
        Some("1".to_string()),
        "notifications:acct-1",
        PhoenixEvent::PhxReply,
        json!({ "status": "ok", "response": { "unread_count": 4 } }),
    ));
    assert_eq!(hub.notification_status("acct-1"), RealtimeStatus::Live);
    hub.inject_frame(PhoenixFrame::push(
        None,
        None,
        "notifications:acct-1",
        PhoenixEvent::Notification,
        json!({ "id": "ntf_99", "unread_count": 5 }),
    ));
    hub.inject_frame(PhoenixFrame::push(
        None,
        None,
        "notifications:acct-1",
        PhoenixEvent::NotificationsMarked,
        json!({ "selection": { "all": true }, "unread_count": 0 }),
    ));

    assert_eq!(
        *received.lock().unwrap(),
        vec![
            NotificationPushEvent::Joined {
                account_slug: "acct-1".to_string(),
                unread_count: 4,
            },
            NotificationPushEvent::NewNotification {
                account_slug: "acct-1".to_string(),
                id: "ntf_99".to_string(),
                unread_count: 5,
            },
            NotificationPushEvent::MarkedRead {
                account_slug: "acct-1".to_string(),
                unread_count: 0,
            },
        ]
    );
}

#[test]
fn account_realtime_custom_events_and_subscription_drop() {
    let account = AccountRealtime::in_memory("acme", "acc_1");
    let seen: Arc<Mutex<Vec<CustomChannelEvent>>> = Arc::new(Mutex::new(Vec::new()));
    let seen_ref = Arc::clone(&seen);

    let sub = account.on_custom_event("app:widgets:acme", move |event| {
        seen_ref.lock().unwrap().push(event.clone());
    });
    account.inject_custom_event("app:widgets:acme", "created", json!({ "id": "w_1" }));
    assert_eq!(seen.lock().unwrap().len(), 1);
    assert_eq!(seen.lock().unwrap()[0].event, "created");

    drop(sub);
    account.inject_custom_event("app:widgets:acme", "deleted", json!({ "id": "w_1" }));
    assert_eq!(seen.lock().unwrap().len(), 1);
}

#[test]
fn retry_policy_matches_goodbase_defaults() {
    assert_eq!(DEFAULT_STALE_TIME, Duration::from_secs(30));
    assert_eq!(
        DEFAULT_INVALIDATION_BATCH_WINDOW,
        Duration::from_millis(100)
    );

    assert!(!should_retry_error(0, &ApiError::Unauthorized));
    assert!(!should_retry_error(0, &ApiError::Forbidden("no".into())));
    assert!(!should_retry_error(
        0,
        &ApiError::NotFound("missing".into())
    ));
    assert!(!should_retry_error(
        0,
        &ApiError::Http {
            status: 401,
            detail: "unauthorized".into(),
        }
    ));
    assert!(!should_retry_error(
        0,
        &ApiError::Http {
            status: 403,
            detail: "forbidden".into(),
        }
    ));
    assert!(!should_retry_error(
        0,
        &ApiError::Http {
            status: 404,
            detail: "not found".into(),
        }
    ));

    assert!(should_retry_error(
        0,
        &ApiError::Transport("timeout".into())
    ));
    assert!(!should_retry_error(
        1,
        &ApiError::Transport("timeout".into())
    ));
    assert!(should_retry_error(
        0,
        &ApiError::Http {
            status: 503,
            detail: "unavailable".into(),
        }
    ));
    assert!(!should_retry_error(
        1,
        &ApiError::Http {
            status: 503,
            detail: "unavailable".into(),
        }
    ));
}

#[test]
fn realtime_hub_connect_works_without_ambient_tokio_runtime() {
    assert!(tokio::runtime::Handle::try_current().is_err());

    let hub = RealtimeHub::in_memory();
    let mut socket = hub.connect(Arc::new(|| Box::pin(async { Err(ApiError::Unauthorized) })));

    let deadline = std::time::Instant::now() + Duration::from_secs(2);
    while hub.socket_status() != SocketStatus::AuthError && std::time::Instant::now() < deadline {
        std::thread::sleep(Duration::from_millis(10));
    }
    assert_eq!(hub.socket_status(), SocketStatus::AuthError);
    socket.disconnect();
}

#[tokio::test]
async fn socket_open_drains_stale_outbound_frames_and_sends_fresh_joins_only() {
    let listener = TcpListener::bind(("127.0.0.1", 0))
        .await
        .expect("bind test ws listener");
    let port = listener.local_addr().expect("listener addr").port();

    let (join_ref_tx, join_ref_rx) = oneshot::channel();
    let (stop_tx, stop_rx) = oneshot::channel::<()>();

    let server_task = tokio::spawn(async move {
        let (stream, _) = listener.accept().await.expect("accept ws tcp");
        let mut ws = accept_async(stream).await.expect("accept ws handshake");

        let first = tokio::time::timeout(Duration::from_secs(2), ws.next())
            .await
            .expect("join frame timeout")
            .expect("ws frame")
            .expect("ws ok");
        let Message::Text(text) = first else {
            panic!("expected text phx_join frame, got {first:?}");
        };
        let join = PhoenixFrame::decode(text.as_str()).expect("decode join");
        assert_eq!(join.topic, "app:changes:acme:files");
        assert_eq!(join.event, PhoenixEvent::PhxJoin);

        let extra = tokio::time::timeout(Duration::from_millis(80), ws.next()).await;
        assert!(
            extra.is_err(),
            "expected no stale duplicate join frame, got {extra:?}"
        );

        let reply = PhoenixFrame::push(
            join.join_ref.clone(),
            join.msg_ref.clone(),
            "app:changes:acme:files",
            PhoenixEvent::PhxReply,
            json!({ "status": "ok", "response": { "v": 1 } }),
        );
        ws.send(Message::Text(reply.encode().expect("encode reply").into()))
            .await
            .expect("send join reply");

        let _ = join_ref_tx.send(join.join_ref);
        let _ = stop_rx.await;
    });

    let config = ApiSocketConfig::new(format!("http://127.0.0.1:{port}"))
        .heartbeat_interval(Duration::from_secs(30))
        .reconnect_steps(vec![Duration::from_millis(20)]);
    let hub = RealtimeHub::new(config);
    let account = hub.account("acme", "acc_acme");

    let initial_join = account.watch_resource("files").expect("watch files");

    let mut socket = hub.connect(Arc::new(|| Box::pin(async { Ok("tok_1".to_string()) })));

    let wire_join_ref = tokio::time::timeout(Duration::from_secs(2), join_ref_rx)
        .await
        .expect("join ref timeout")
        .expect("join ref channel");
    assert_ne!(wire_join_ref, initial_join.join_ref);

    tokio::time::timeout(Duration::from_secs(2), async {
        while account.resource_status("files") != RealtimeStatus::Live {
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .expect("invalidation channel becomes live");

    socket.disconnect();
    let _ = stop_tx.send(());
    server_task.await.expect("join server task");
}

#[tokio::test]
async fn heartbeat_reply_keeps_connection_alive_and_missed_reply_triggers_reconnect() {
    let listener = TcpListener::bind(("127.0.0.1", 0))
        .await
        .expect("bind heartbeat test listener");
    let port = listener.local_addr().expect("listener addr").port();

    let (reconnected_tx, reconnected_rx) = oneshot::channel::<()>();
    let (stop_tx, stop_rx) = oneshot::channel::<()>();

    let server_task = tokio::spawn(async move {
        let (stream1, _) = listener.accept().await.expect("accept first connection");
        let mut ws1 = accept_async(stream1).await.expect("ws handshake 1");

        let hb1_msg = tokio::time::timeout(Duration::from_secs(2), ws1.next())
            .await
            .expect("heartbeat 1 timeout")
            .expect("hb1 frame")
            .expect("hb1 ok");
        let Message::Text(hb1_text) = hb1_msg else {
            panic!("expected heartbeat 1 text frame, got {hb1_msg:?}");
        };
        let hb1 = PhoenixFrame::decode(hb1_text.as_str()).expect("decode hb1");
        assert_eq!(hb1.topic, "phoenix");
        assert_eq!(hb1.event, PhoenixEvent::Heartbeat);
        assert!(hb1.msg_ref.is_some());

        let hb1_reply = PhoenixFrame::push(
            None,
            hb1.msg_ref.clone(),
            "phoenix",
            PhoenixEvent::PhxReply,
            json!({ "status": "ok", "response": {} }),
        );
        ws1.send(Message::Text(
            hb1_reply.encode().expect("encode hb1 reply").into(),
        ))
        .await
        .expect("send hb1 reply");

        let hb2_msg = tokio::time::timeout(Duration::from_secs(2), ws1.next())
            .await
            .expect("heartbeat 2 timeout")
            .expect("hb2 frame")
            .expect("hb2 ok");
        let Message::Text(hb2_text) = hb2_msg else {
            panic!("expected heartbeat 2 text frame, got {hb2_msg:?}");
        };
        let hb2 = PhoenixFrame::decode(hb2_text.as_str()).expect("decode hb2");
        assert_eq!(hb2.topic, "phoenix");
        assert_eq!(hb2.event, PhoenixEvent::Heartbeat);
        assert_ne!(hb2.msg_ref, hb1.msg_ref);

        let (stream2, _) = tokio::time::timeout(Duration::from_secs(2), listener.accept())
            .await
            .expect("reconnect after missed heartbeat reply")
            .expect("accept second connection");
        let _ws2 = accept_async(stream2).await.expect("ws handshake 2");
        let _ = reconnected_tx.send(());
        let _ = stop_rx.await;
    });

    let config = ApiSocketConfig::new(format!("http://127.0.0.1:{port}"))
        .heartbeat_interval(Duration::from_millis(80))
        .reconnect_steps(vec![Duration::from_millis(20)]);
    let hub = RealtimeHub::new(config);

    let first_fetches = Arc::new(AtomicUsize::new(0));
    let first_fetches_ref = Arc::clone(&first_fetches);
    let mut socket1 = hub.connect(Arc::new(move || {
        first_fetches_ref.fetch_add(1, Ordering::SeqCst);
        Box::pin(async { Ok("tok_hb".to_string()) })
    }));

    tokio::time::timeout(Duration::from_secs(3), reconnected_rx)
        .await
        .expect("reconnected signal")
        .expect("reconnected channel");

    assert_eq!(first_fetches.load(Ordering::SeqCst), 2);

    let second_fetches = Arc::new(AtomicUsize::new(0));
    let second_fetches_ref = Arc::clone(&second_fetches);
    let mut socket2 = hub.connect(Arc::new(move || {
        second_fetches_ref.fetch_add(1, Ordering::SeqCst);
        Box::pin(async { Err(ApiError::Unauthorized) })
    }));

    tokio::time::sleep(Duration::from_millis(120)).await;
    assert_eq!(first_fetches.load(Ordering::SeqCst), 2);
    assert_eq!(second_fetches.load(Ordering::SeqCst), 1);

    socket2.disconnect();
    socket1.disconnect();
    let _ = stop_tx.send(());
    server_task.await.expect("join server task");
}

enum ScriptedStep {
    Immediate(Result<Vec<String>, ApiError>),
    Gated {
        gate: oneshot::Receiver<()>,
        result: Result<Vec<String>, ApiError>,
    },
}

struct ScriptedBackend {
    fetch_count: AtomicUsize,
    steps: Mutex<VecDeque<ScriptedStep>>,
}

impl ScriptedBackend {
    fn new(steps: Vec<ScriptedStep>) -> Arc<Self> {
        Arc::new(Self {
            fetch_count: AtomicUsize::new(0),
            steps: Mutex::new(VecDeque::from(steps)),
        })
    }

    fn fetches(&self) -> usize {
        self.fetch_count.load(Ordering::SeqCst)
    }
}

#[derive(Clone)]
struct ScriptedFilesQuery {
    folder: String,
    backend: Arc<ScriptedBackend>,
}

impl PartialEq for ScriptedFilesQuery {
    fn eq(&self, other: &Self) -> bool {
        self.folder == other.folder
    }
}

impl Eq for ScriptedFilesQuery {}

impl Hash for ScriptedFilesQuery {
    fn hash<H: Hasher>(&self, state: &mut H) {
        self.folder.hash(state);
    }
}

impl Query for ScriptedFilesQuery {
    type Output = Vec<String>;
    const RESOURCE: Option<&'static str> = Some("files");

    fn fetch<'a>(
        &'a self,
        _client: &'a AccountClient,
    ) -> BoxFuture<'a, Result<Self::Output, ApiError>> {
        let backend = Arc::clone(&self.backend);
        Box::pin(async move {
            backend.fetch_count.fetch_add(1, Ordering::SeqCst);
            let step = backend
                .steps
                .lock()
                .unwrap()
                .pop_front()
                .expect("scripted query step available");
            match step {
                ScriptedStep::Immediate(res) => res,
                ScriptedStep::Gated { gate, result } => {
                    let _ = gate.await;
                    result
                }
            }
        })
    }
}

struct FilesView {
    handle: QueryHandle<ScriptedFilesQuery>,
}

impl FilesView {
    fn new(
        queries: &QueryClient,
        query: ScriptedFilesQuery,
        client: AccountClient,
        cx: &mut Context<Self>,
    ) -> Self {
        Self {
            handle: queries.watch(query, client, cx),
        }
    }

    fn new_bound(queries: &QueryClient, query: ScriptedFilesQuery, cx: &mut Context<Self>) -> Self {
        Self {
            handle: queries.watch_bound(query, cx),
        }
    }
}

impl Render for FilesView {
    fn render(&mut self, _window: &mut Window, _cx: &mut Context<Self>) -> impl IntoElement {
        div().child("files")
    }
}

#[gpui_kit::test]
fn two_views_watching_same_query_share_entity_and_single_fetch(cx: &mut TestAppContext) {
    let backend = ScriptedBackend::new(vec![ScriptedStep::Immediate(Ok(vec![
        "README.md".to_string(),
        "logo.png".to_string(),
    ]))]);
    let queries = QueryClient::new();
    let client = test_account_client();
    let query = ScriptedFilesQuery {
        folder: "root".to_string(),
        backend: Arc::clone(&backend),
    };

    let view_a =
        cx.update(|cx| cx.new(|cx| FilesView::new(&queries, query.clone(), client.clone(), cx)));
    let view_b = cx.update(|cx| cx.new(|cx| FilesView::new(&queries, query.clone(), client, cx)));

    let entity_a = cx.read(|cx| view_a.read(cx).handle.entity().unwrap().entity_id());
    let entity_b = cx.read(|cx| view_b.read(cx).handle.entity().unwrap().entity_id());
    assert_eq!(entity_a, entity_b);

    let notifies_a = Arc::new(AtomicUsize::new(0));
    let notifies_b = Arc::new(AtomicUsize::new(0));
    let na = Arc::clone(&notifies_a);
    let nb = Arc::clone(&notifies_b);
    let _obs_a = cx.update(|cx| {
        cx.observe(&view_a, move |_, _| {
            na.fetch_add(1, Ordering::SeqCst);
        })
    });
    let _obs_b = cx.update(|cx| {
        cx.observe(&view_b, move |_, _| {
            nb.fetch_add(1, Ordering::SeqCst);
        })
    });

    cx.run_until_parked();

    assert_eq!(backend.fetches(), 1);
    assert!(notifies_a.load(Ordering::SeqCst) >= 1);
    assert!(notifies_b.load(Ordering::SeqCst) >= 1);

    let state_a = cx.read(|cx| view_a.read(cx).handle.read(cx).clone());
    let state_b = cx.read(|cx| view_b.read(cx).handle.read(cx).clone());
    assert_eq!(state_a.status, FetchStatus::Idle);
    assert_eq!(state_b.status, FetchStatus::Idle);
    assert_eq!(
        state_a.data.as_deref(),
        Some(&vec!["README.md".to_string(), "logo.png".to_string()])
    );
    assert!(Arc::ptr_eq(
        state_a.data.as_ref().unwrap(),
        state_b.data.as_ref().unwrap()
    ));
}

#[gpui_kit::test]
fn invalidate_resource_batches_refetches_keeps_previous_data_and_schedules_trailing(
    cx: &mut TestAppContext,
) {
    let (gate_tx, gate_rx) = oneshot::channel();
    let backend = ScriptedBackend::new(vec![
        ScriptedStep::Immediate(Ok(vec!["v1".to_string()])),
        ScriptedStep::Gated {
            gate: gate_rx,
            result: Ok(vec!["v2".to_string()]),
        },
        ScriptedStep::Immediate(Ok(vec!["v3".to_string()])),
    ]);

    let queries = QueryClient::new();
    let client = test_account_client();
    let query = ScriptedFilesQuery {
        folder: "root".to_string(),
        backend: Arc::clone(&backend),
    };

    let view = cx.update(|cx| cx.new(|cx| FilesView::new(&queries, query, client, cx)));
    cx.run_until_parked();

    assert_eq!(backend.fetches(), 1);
    let initial = cx.read(|cx| view.read(cx).handle.read(cx).clone());
    assert_eq!(initial.status, FetchStatus::Idle);
    assert_eq!(initial.data.as_deref(), Some(&vec!["v1".to_string()]));

    queries.invalidate_resource("files");
    queries.invalidate_resource("files");
    queries.invalidate_resource("files");
    cx.run_until_parked();
    assert_eq!(backend.fetches(), 1);

    cx.executor().advance_clock(Duration::from_millis(100));
    cx.run_until_parked();

    assert_eq!(backend.fetches(), 2);
    let refreshing = cx.read(|cx| view.read(cx).handle.read(cx).clone());
    assert_eq!(refreshing.status, FetchStatus::Refreshing);
    assert_eq!(refreshing.data.as_deref(), Some(&vec!["v1".to_string()]));

    queries.invalidate_resource("files");
    cx.run_until_parked();
    cx.executor().advance_clock(Duration::from_millis(100));
    cx.run_until_parked();
    assert_eq!(backend.fetches(), 2);

    gate_tx.send(()).expect("release fetch #2");
    cx.run_until_parked();
    let after_second = cx.read(|cx| view.read(cx).handle.read(cx).clone());
    assert_eq!(after_second.data.as_deref(), Some(&vec!["v2".to_string()]));
    assert_eq!(backend.fetches(), 2);

    cx.executor().advance_clock(Duration::from_millis(100));
    cx.run_until_parked();
    assert_eq!(backend.fetches(), 3);
    let final_state = cx.read(|cx| view.read(cx).handle.read(cx).clone());
    assert_eq!(final_state.status, FetchStatus::Idle);
    assert_eq!(final_state.data.as_deref(), Some(&vec!["v3".to_string()]));
}

#[gpui_kit::test]
fn access_revoked_purges_cached_entries_immediately(cx: &mut TestAppContext) {
    let backend = ScriptedBackend::new(vec![
        ScriptedStep::Immediate(Ok(vec!["secret.pdf".to_string()])),
        ScriptedStep::Immediate(Ok(vec!["other.pdf".to_string()])),
    ]);
    let queries = QueryClient::new();
    let realtime = AccountRealtime::in_memory("acme", "acc_acme");
    let _rt_sub = queries.bind_realtime(&realtime);
    let client = test_account_client();

    let query_a = ScriptedFilesQuery {
        folder: "a".to_string(),
        backend: Arc::clone(&backend),
    };
    let query_b = ScriptedFilesQuery {
        folder: "b".to_string(),
        backend: Arc::clone(&backend),
    };

    let view_a =
        cx.update(|cx| cx.new(|cx| FilesView::new(&queries, query_a.clone(), client.clone(), cx)));
    let view_b =
        cx.update(|cx| cx.new(|cx| FilesView::new(&queries, query_b.clone(), client.clone(), cx)));
    cx.run_until_parked();

    assert_eq!(queries.cached_entry_count(), 2);
    assert!(queries.contains(&query_a));
    assert!(queries.contains(&query_b));
    assert!(cx.read(|cx| view_a.read(cx).handle.read(cx).data.is_some()));

    realtime.inject_invalidation(InvalidationEvent::AccessRevoked {
        resource: "files".to_string(),
    });
    assert_eq!(queries.cached_entry_count(), 0);
    assert!(!queries.contains(&query_a));
    assert!(!queries.contains(&query_b));

    cx.run_until_parked();
    let purged_a = cx.read(|cx| view_a.read(cx).handle.read(cx).clone());
    let purged_b = cx.read(|cx| view_b.read(cx).handle.read(cx).clone());
    assert!(purged_a.data.is_none());
    assert_eq!(purged_a.status, FetchStatus::Idle);
    assert!(purged_b.data.is_none());

    let backend2 = ScriptedBackend::new(vec![ScriptedStep::Immediate(Ok(vec![
        "direct.pdf".to_string(),
    ]))]);
    let query_c = ScriptedFilesQuery {
        folder: "c".to_string(),
        backend: backend2,
    };
    let view_c = cx.update(|cx| cx.new(|cx| FilesView::new(&queries, query_c.clone(), client, cx)));
    cx.run_until_parked();
    assert!(cx.read(|cx| view_c.read(cx).handle.read(cx).data.is_some()));

    cx.update(|cx| queries.purge_resource("files", cx));
    assert!(!queries.contains(&query_c));
    assert!(cx.read(|cx| view_c.read(cx).handle.read(cx).data.is_none()));
}

#[gpui_kit::test]
fn non_retryable_errors_do_not_retry_and_transient_errors_retry_once(cx: &mut TestAppContext) {
    let client = test_account_client();

    let b401 = ScriptedBackend::new(vec![ScriptedStep::Immediate(Err(ApiError::Unauthorized))]);
    let q401 = QueryClient::new();
    let v401 = cx.update(|cx| {
        cx.new(|cx| {
            FilesView::new(
                &q401,
                ScriptedFilesQuery {
                    folder: "u401".to_string(),
                    backend: Arc::clone(&b401),
                },
                client.clone(),
                cx,
            )
        })
    });
    cx.run_until_parked();
    assert_eq!(b401.fetches(), 1);
    assert_eq!(
        cx.read(|cx| v401.read(cx).handle.read(cx).error.as_deref().cloned()),
        Some(ApiError::Unauthorized)
    );

    let b403 = ScriptedBackend::new(vec![ScriptedStep::Immediate(Err(ApiError::Forbidden(
        "denied".to_string(),
    )))]);
    let q403 = QueryClient::new();
    let v403 = cx.update(|cx| {
        cx.new(|cx| {
            FilesView::new(
                &q403,
                ScriptedFilesQuery {
                    folder: "f403".to_string(),
                    backend: Arc::clone(&b403),
                },
                client.clone(),
                cx,
            )
        })
    });
    cx.run_until_parked();
    assert_eq!(b403.fetches(), 1);
    assert!(matches!(
        cx.read(|cx| v403.read(cx).handle.read(cx).error.as_deref().cloned()),
        Some(ApiError::Forbidden(_))
    ));

    let b404 = ScriptedBackend::new(vec![ScriptedStep::Immediate(Err(ApiError::NotFound(
        "gone".to_string(),
    )))]);
    let q404 = QueryClient::new();
    let v404 = cx.update(|cx| {
        cx.new(|cx| {
            FilesView::new(
                &q404,
                ScriptedFilesQuery {
                    folder: "n404".to_string(),
                    backend: Arc::clone(&b404),
                },
                client.clone(),
                cx,
            )
        })
    });
    cx.run_until_parked();
    assert_eq!(b404.fetches(), 1);
    assert!(matches!(
        cx.read(|cx| v404.read(cx).handle.read(cx).error.as_deref().cloned()),
        Some(ApiError::NotFound(_))
    ));

    let b_transient_ok = ScriptedBackend::new(vec![
        ScriptedStep::Immediate(Err(ApiError::Transport("reset".to_string()))),
        ScriptedStep::Immediate(Ok(vec!["recovered.txt".to_string()])),
    ]);
    let q_ok = QueryClient::new();
    let v_ok = cx.update(|cx| {
        cx.new(|cx| {
            FilesView::new(
                &q_ok,
                ScriptedFilesQuery {
                    folder: "retry_ok".to_string(),
                    backend: Arc::clone(&b_transient_ok),
                },
                client.clone(),
                cx,
            )
        })
    });
    cx.run_until_parked();
    assert_eq!(b_transient_ok.fetches(), 2);
    let ok_state = cx.read(|cx| v_ok.read(cx).handle.read(cx).clone());
    assert!(ok_state.error.is_none());
    assert_eq!(
        ok_state.data.as_deref(),
        Some(&vec!["recovered.txt".to_string()])
    );

    let b_transient_fail = ScriptedBackend::new(vec![
        ScriptedStep::Immediate(Err(ApiError::Transport("down 1".to_string()))),
        ScriptedStep::Immediate(Err(ApiError::Transport("down 2".to_string()))),
        ScriptedStep::Immediate(Ok(vec!["never reached".to_string()])),
    ]);
    let q_fail = QueryClient::new();
    let v_fail = cx.update(|cx| {
        cx.new(|cx| {
            FilesView::new(
                &q_fail,
                ScriptedFilesQuery {
                    folder: "retry_fail".to_string(),
                    backend: Arc::clone(&b_transient_fail),
                },
                client,
                cx,
            )
        })
    });
    cx.run_until_parked();
    assert_eq!(b_transient_fail.fetches(), 2);
    assert_eq!(
        cx.read(|cx| v_fail.read(cx).handle.read(cx).error.as_deref().cloned()),
        Some(ApiError::Transport("down 2".to_string()))
    );
}

#[gpui_kit::test]
fn watch_bound_and_update_cached_in_notify_observers(cx: &mut TestAppContext) {
    let backend = ScriptedBackend::new(vec![ScriptedStep::Immediate(Ok(vec!["a".to_string()]))]);
    let queries = QueryClient::with_client(test_account_client());
    let query = ScriptedFilesQuery {
        folder: "bound".to_string(),
        backend,
    };

    let view = cx.update(|cx| cx.new(|cx| FilesView::new_bound(&queries, query.clone(), cx)));
    let notifications = Arc::new(AtomicUsize::new(0));
    let n = Arc::clone(&notifications);
    let _obs = cx.update(|cx| {
        cx.observe(&view, move |_, _| {
            n.fetch_add(1, Ordering::SeqCst);
        })
    });

    cx.run_until_parked();
    let before = notifications.load(Ordering::SeqCst);

    let updated = cx.update(|cx| {
        queries.update_cached_in(&query, cx, |items| {
            items.push("b".to_string());
        })
    });
    assert!(updated);
    cx.run_until_parked();

    assert!(notifications.load(Ordering::SeqCst) > before);
    let state = cx.read(|cx| view.read(cx).handle.read(cx).clone());
    assert_eq!(
        state.data.as_deref(),
        Some(&vec!["a".to_string(), "b".to_string()])
    );

    let pending: QueryHandle<ScriptedFilesQuery> = QueryHandle::pending();
    assert_eq!(pending.state().status, FetchStatus::Loading);
    assert_eq!(AccountRealtime::new().status(), RealtimeStatus::Idle);
    queries.invalidate(&query);
    assert_eq!(queries.invalidated_resources(), vec!["files".to_string()]);
}

#[derive(Clone, PartialEq, Eq, Hash)]
struct StaticDetailQuery {
    id: usize,
}

impl Query for StaticDetailQuery {
    type Output = usize;
    const RESOURCE: Option<&'static str> = Some("items");

    fn fetch<'a>(
        &'a self,
        _client: &'a AccountClient,
    ) -> BoxFuture<'a, Result<Self::Output, ApiError>> {
        let id = self.id;
        Box::pin(async move { Ok(id) })
    }
}

struct MultiDetailView {
    handles: Vec<QueryHandle<StaticDetailQuery>>,
}

impl Render for MultiDetailView {
    fn render(&mut self, _window: &mut Window, _cx: &mut Context<Self>) -> impl IntoElement {
        div().child("details")
    }
}

#[gpui_kit::test]
fn idle_cache_entries_evict_oldest_and_invalidated_history_is_capped(cx: &mut TestAppContext) {
    let queries = QueryClient::new();
    let client = test_account_client();

    let active_view = cx.update(|cx| {
        cx.new(|_| MultiDetailView {
            handles: Vec::new(),
        })
    });
    let ephemeral_view = cx.update(|cx| {
        cx.new(|_| MultiDetailView {
            handles: Vec::new(),
        })
    });

    let active_a = StaticDetailQuery { id: 10_000 };
    let active_b = StaticDetailQuery { id: 10_001 };
    cx.update(|cx| {
        active_view.update(cx, |view, cx| {
            view.handles
                .push(queries.watch(active_a.clone(), client.clone(), cx));
            view.handles
                .push(queries.watch(active_b.clone(), client.clone(), cx));
        });
    });

    let total_ephemeral = MAX_IDLE_CACHE_ENTRIES + 10;
    for id in 0..total_ephemeral {
        let query = StaticDetailQuery { id };
        let client_clone = client.clone();
        cx.update(|cx| {
            ephemeral_view.update(cx, |view, cx| {
                let handle = queries.watch(query, client_clone, cx);
                view.handles.push(handle);
                view.handles.clear();
            });
        });
    }
    cx.run_until_parked();

    assert_eq!(queries.cached_entry_count(), MAX_IDLE_CACHE_ENTRIES + 2);
    assert!(queries.contains(&active_a));
    assert!(queries.contains(&active_b));
    for evicted_id in 0..10 {
        assert!(!queries.contains(&StaticDetailQuery { id: evicted_id }));
    }
    for retained_id in 10..total_ephemeral {
        assert!(queries.contains(&StaticDetailQuery { id: retained_id }));
    }

    let total_invalidations = MAX_INVALIDATED_HISTORY + 25;
    for idx in 0..total_invalidations {
        queries.invalidate_resource(format!("res_{idx}"));
    }
    let history = queries.invalidated_resources();
    assert_eq!(history.len(), MAX_INVALIDATED_HISTORY);
    assert_eq!(history.first().map(String::as_str), Some("res_25"));
    let expected_last = format!("res_{}", total_invalidations - 1);
    assert_eq!(
        history.last().map(String::as_str),
        Some(expected_last.as_str())
    );
}
