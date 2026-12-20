//! Account-scoped Phoenix Channels v2 realtime runtime (`ApiSocket`, `RealtimeHub`, `AccountRealtime`).
//!
//! Implements Goodbase's `/api/v1/socket/websocket` wire protocol:
//! - Phoenix v2 5-element JSON array frames (`[join_ref, ref, topic, event, payload]`).
//! - Heartbeat and `[1s, 2s, 5s, 10s]` reconnect backoff matching `@agoodway/goodbase-api-client`.
//! - `app:changes:<account_slug>:<resource>` resource invalidation channels with `{ "v": 1 }` validation.
//! - Multi-account `notifications:<account_slug>` subscriptions capped at [`DEFAULT_MAX_NOTIFICATION_ACCOUNTS`].
//! - In-memory frame and event injection for headless GPUI tests.

use std::collections::{HashMap, VecDeque};
use std::fmt;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use futures_util::{SinkExt, StreamExt};
use goodbase_client::{ApiError, BoxFuture};
use serde_json::{Value, json};
use tokio::sync::{broadcast, mpsc, watch};
use tokio::task::JoinHandle;
use tokio_tungstenite::connect_async;
use tokio_tungstenite::tungstenite::Message;
use url::Url;

/// Default WebSocket path for Goodbase's `ApiSocket`.
pub const DEFAULT_SOCKET_PATH: &str = "/api/v1/socket/websocket";

/// Phoenix Channels serializer version expected by `GoodBaseWeb.ApiSocket`.
pub const PHOENIX_VSN: &str = "2.0.0";

/// Default Phoenix heartbeat interval.
pub const DEFAULT_HEARTBEAT_INTERVAL: Duration = Duration::from_secs(30);

/// Reconnect backoff schedule matching `packages/api-client/src/socket.ts`.
pub const RECONNECT_BACKOFF_STEPS: [Duration; 4] = [
    Duration::from_secs(1),
    Duration::from_secs(2),
    Duration::from_secs(5),
    Duration::from_secs(10),
];

/// Upper bound on concurrent `notifications:<account_slug>` subscriptions per hub.
pub const DEFAULT_MAX_NOTIFICATION_ACCOUNTS: usize = 20;

const BROADCAST_CAPACITY: usize = 128;
const CONNECT_TIMEOUT: Duration = Duration::from_secs(15);

/// Returns the reconnect backoff duration for a 1-based reconnect attempt.
pub fn reconnect_delay(attempt: usize) -> Duration {
    reconnect_delay_for_steps(&RECONNECT_BACKOFF_STEPS, attempt)
}

fn reconnect_delay_for_steps(steps: &[Duration], attempt: usize) -> Duration {
    if steps.is_empty() {
        return Duration::from_secs(10);
    }
    let idx = attempt.saturating_sub(1).min(steps.len() - 1);
    steps[idx]
}

/// Derives the Goodbase `ApiSocket` WebSocket URL from an HTTP(S) base URL.
///
/// Maps `https` -> `wss` and `http` -> `ws`, defaults empty `socket_path` to
/// [`DEFAULT_SOCKET_PATH`], and attaches `?vsn=2.0.0`.
pub fn to_websocket_url(base_url: &str, socket_path: &str) -> Result<String, String> {
    build_websocket_url(base_url, socket_path, None)
}

/// Derives the Goodbase `ApiSocket` WebSocket URL with a short-lived handshake token
/// attached as `?token=...&vsn=2.0.0`.
pub fn to_websocket_url_with_token(
    base_url: &str,
    socket_path: &str,
    token: &str,
) -> Result<String, String> {
    let trimmed = token.trim();
    if trimmed.is_empty() {
        return Err("socket token must not be empty".to_string());
    }
    build_websocket_url(base_url, socket_path, Some(trimmed))
}

fn build_websocket_url(
    base_url: &str,
    socket_path: &str,
    token: Option<&str>,
) -> Result<String, String> {
    let mut url = Url::parse(base_url.trim()).map_err(|err| format!("invalid base URL: {err}"))?;
    if url.host_str().is_none() {
        return Err("base URL must include a host".to_string());
    }

    let ws_scheme = match url.scheme() {
        "https" | "wss" => "wss",
        "http" | "ws" => "ws",
        other => return Err(format!("unsupported URL scheme: {other}")),
    };
    url.set_scheme(ws_scheme)
        .map_err(|()| format!("failed to set WebSocket scheme {ws_scheme}"))?;

    let effective_path = if socket_path.trim().is_empty() {
        DEFAULT_SOCKET_PATH
    } else {
        socket_path.trim()
    };
    let base_path = url.path().trim_end_matches('/');
    let rel_path = effective_path.trim_start_matches('/');
    let combined_path = if rel_path.is_empty() {
        DEFAULT_SOCKET_PATH.to_string()
    } else {
        format!("{base_path}/{rel_path}")
    };

    url.set_path(&combined_path);
    url.set_fragment(None);
    url.set_query(None);
    {
        let mut pairs = url.query_pairs_mut();
        if let Some(tok) = token {
            pairs.append_pair("token", tok);
        }
        pairs.append_pair("vsn", PHOENIX_VSN);
    }
    Ok(url.to_string())
}

/// Validates a Goodbase account slug (`/^[a-z0-9]+(-[a-z0-9]+)*$/`).
pub fn valid_account_slug(slug: &str) -> bool {
    if slug.is_empty() {
        return false;
    }
    let bytes = slug.as_bytes();
    if bytes[0] == b'-' || bytes[bytes.len() - 1] == b'-' {
        return false;
    }
    let mut prev_dash = false;
    for &b in bytes {
        if b == b'-' {
            if prev_dash {
                return false;
            }
            prev_dash = true;
        } else if b.is_ascii_lowercase() || b.is_ascii_digit() {
            prev_dash = false;
        } else {
            return false;
        }
    }
    true
}

/// Validates a Goodbase invalidation resource name (`/^[a-z][a-z0-9_]{0,62}$/`).
pub fn valid_resource_name(resource: &str) -> bool {
    let bytes = resource.as_bytes();
    if bytes.is_empty() || bytes.len() > 63 {
        return false;
    }
    if !bytes[0].is_ascii_lowercase() {
        return false;
    }
    bytes[1..]
        .iter()
        .all(|&b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'_')
}

/// Builds and validates an `app:changes:<account_slug>:<resource>` topic.
pub fn invalidation_topic(account_slug: &str, resource: &str) -> Result<String, String> {
    if !valid_account_slug(account_slug) || !valid_resource_name(resource) {
        return Err("Invalid realtime target".to_string());
    }
    Ok(format!("app:changes:{account_slug}:{resource}"))
}

/// Parses and validates an `app:changes:<account_slug>:<resource>` topic.
pub fn parse_invalidation_topic(topic: &str) -> Option<(&str, &str)> {
    let rest = topic.strip_prefix("app:changes:")?;
    let (slug, resource) = rest.split_once(':')?;
    if resource.contains(':') || !valid_account_slug(slug) || !valid_resource_name(resource) {
        return None;
    }
    Some((slug, resource))
}

/// Builds and validates a `notifications:<account_slug>` topic.
pub fn notification_topic(account_slug: &str) -> Result<String, String> {
    if !valid_account_slug(account_slug) {
        return Err("Invalid notification account slug".to_string());
    }
    Ok(format!("notifications:{account_slug}"))
}

/// Parses and validates a `notifications:<account_slug>` topic.
pub fn parse_notification_topic(topic: &str) -> Option<&str> {
    let slug = topic.strip_prefix("notifications:")?;
    valid_account_slug(slug).then_some(slug)
}

/// Result of validating an `app:changes:*` payload against `{ "v": 1 }`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum InvalidationPayloadCheck {
    Valid,
    UnsupportedVersion,
    Malformed,
}

/// Validates an invalidation frame payload against Goodbase's `{ "v": 1 }` contract.
pub fn validate_invalidation_payload(payload: &Value) -> InvalidationPayloadCheck {
    let Some(map) = payload.as_object() else {
        return InvalidationPayloadCheck::Malformed;
    };
    match map.get("v") {
        Some(Value::Number(n)) if n.as_u64() == Some(1) => {
            if map.len() == 1 {
                InvalidationPayloadCheck::Valid
            } else {
                InvalidationPayloadCheck::Malformed
            }
        }
        Some(_) => InvalidationPayloadCheck::UnsupportedVersion,
        None => InvalidationPayloadCheck::Malformed,
    }
}

/// Well-known Phoenix Channels and Goodbase event names.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PhoenixEvent {
    PhxJoin,
    PhxLeave,
    Heartbeat,
    PhxReply,
    PhxError,
    PhxClose,
    Invalidate,
    AccessRevoked,
    Notification,
    NotificationsMarked,
    Custom(String),
}

impl PhoenixEvent {
    pub fn as_str(&self) -> &str {
        match self {
            Self::PhxJoin => "phx_join",
            Self::PhxLeave => "phx_leave",
            Self::Heartbeat => "heartbeat",
            Self::PhxReply => "phx_reply",
            Self::PhxError => "phx_error",
            Self::PhxClose => "phx_close",
            Self::Invalidate => "invalidate",
            Self::AccessRevoked => "access_revoked",
            Self::Notification => "notification",
            Self::NotificationsMarked => "notifications_marked",
            Self::Custom(name) => name.as_str(),
        }
    }
}

impl From<&str> for PhoenixEvent {
    fn from(value: &str) -> Self {
        match value {
            "phx_join" => Self::PhxJoin,
            "phx_leave" => Self::PhxLeave,
            "heartbeat" => Self::Heartbeat,
            "phx_reply" => Self::PhxReply,
            "phx_error" => Self::PhxError,
            "phx_close" => Self::PhxClose,
            "invalidate" => Self::Invalidate,
            "access_revoked" => Self::AccessRevoked,
            "notification" => Self::Notification,
            "notifications_marked" => Self::NotificationsMarked,
            other => Self::Custom(other.to_string()),
        }
    }
}

impl From<String> for PhoenixEvent {
    fn from(value: String) -> Self {
        Self::from(value.as_str())
    }
}

impl fmt::Display for PhoenixEvent {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.as_str())
    }
}

/// Decoding failure for a Phoenix Channels v2 JSON array frame.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum FrameError {
    InvalidJson(String),
    InvalidShape(&'static str),
}

impl fmt::Display for FrameError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::InvalidJson(msg) => write!(f, "invalid JSON frame: {msg}"),
            Self::InvalidShape(msg) => write!(f, "invalid Phoenix v2 frame shape: {msg}"),
        }
    }
}

impl std::error::Error for FrameError {}

/// Status carried inside a `phx_reply` payload.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ReplyStatus {
    Ok,
    Error,
    Other(String),
}

/// Parsed `phx_reply` payload (`{ "status": ..., "response": ... }`).
#[derive(Debug, Clone, PartialEq)]
pub struct PhxReply {
    pub status: ReplyStatus,
    pub response: Value,
}

impl PhxReply {
    /// Extracts `response.reason` if present and a string.
    pub fn error_reason(&self) -> Option<&str> {
        self.response.get("reason").and_then(Value::as_str)
    }
}

/// Phoenix Channels v2 JSON array frame (`[join_ref, ref, topic, event, payload]`).
#[derive(Debug, Clone, PartialEq)]
pub struct PhoenixFrame {
    pub join_ref: Option<String>,
    pub msg_ref: Option<String>,
    pub topic: String,
    pub event: PhoenixEvent,
    pub payload: Value,
}

impl PhoenixFrame {
    pub fn phx_join(
        join_ref: impl Into<String>,
        msg_ref: impl Into<String>,
        topic: impl Into<String>,
        payload: Value,
    ) -> Self {
        Self {
            join_ref: Some(join_ref.into()),
            msg_ref: Some(msg_ref.into()),
            topic: topic.into(),
            event: PhoenixEvent::PhxJoin,
            payload,
        }
    }

    pub fn phx_leave(
        join_ref: Option<String>,
        msg_ref: impl Into<String>,
        topic: impl Into<String>,
    ) -> Self {
        Self {
            join_ref,
            msg_ref: Some(msg_ref.into()),
            topic: topic.into(),
            event: PhoenixEvent::PhxLeave,
            payload: json!({}),
        }
    }

    pub fn heartbeat(msg_ref: impl Into<String>) -> Self {
        Self {
            join_ref: None,
            msg_ref: Some(msg_ref.into()),
            topic: "phoenix".to_string(),
            event: PhoenixEvent::Heartbeat,
            payload: json!({}),
        }
    }

    pub fn push(
        join_ref: Option<String>,
        msg_ref: Option<String>,
        topic: impl Into<String>,
        event: impl Into<PhoenixEvent>,
        payload: Value,
    ) -> Self {
        Self {
            join_ref,
            msg_ref,
            topic: topic.into(),
            event: event.into(),
            payload,
        }
    }

    /// Encodes this frame to a Phoenix v2 JSON array string.
    pub fn encode(&self) -> Result<String, serde_json::Error> {
        let array = Value::Array(vec![
            self.join_ref.clone().map_or(Value::Null, Value::String),
            self.msg_ref.clone().map_or(Value::Null, Value::String),
            Value::String(self.topic.clone()),
            Value::String(self.event.as_str().to_string()),
            self.payload.clone(),
        ]);
        serde_json::to_string(&array)
    }

    /// Decodes a Phoenix v2 JSON array string (`[join_ref, ref, topic, event, payload]`).
    pub fn decode(raw: &str) -> Result<Self, FrameError> {
        let value: Value =
            serde_json::from_str(raw).map_err(|err| FrameError::InvalidJson(err.to_string()))?;
        let Some(items) = value.as_array() else {
            return Err(FrameError::InvalidShape("expected JSON array"));
        };
        if items.len() != 5 {
            return Err(FrameError::InvalidShape("expected exactly 5 elements"));
        }

        let join_ref = parse_optional_string(&items[0], "join_ref must be string or null")?;
        let msg_ref = parse_optional_string(&items[1], "ref must be string or null")?;
        let topic = items[2]
            .as_str()
            .ok_or(FrameError::InvalidShape("topic must be a string"))?
            .to_string();
        let event = PhoenixEvent::from(
            items[3]
                .as_str()
                .ok_or(FrameError::InvalidShape("event must be a string"))?,
        );
        let payload = items[4].clone();

        Ok(Self {
            join_ref,
            msg_ref,
            topic,
            event,
            payload,
        })
    }

    /// Parses this frame's payload as a `phx_reply` if `self.event == PhoenixEvent::PhxReply`.
    pub fn as_reply(&self) -> Option<PhxReply> {
        if self.event != PhoenixEvent::PhxReply {
            return None;
        }
        let map = self.payload.as_object()?;
        let status_str = map.get("status")?.as_str()?;
        let status = match status_str {
            "ok" => ReplyStatus::Ok,
            "error" => ReplyStatus::Error,
            other => ReplyStatus::Other(other.to_string()),
        };
        let response = map.get("response").cloned().unwrap_or(Value::Null);
        Some(PhxReply { status, response })
    }
}

fn parse_optional_string(
    value: &Value,
    err_msg: &'static str,
) -> Result<Option<String>, FrameError> {
    match value {
        Value::Null => Ok(None),
        Value::String(s) => Ok(Some(s.clone())),
        _ => Err(FrameError::InvalidShape(err_msg)),
    }
}

/// Connection status for an account's realtime subscriptions.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum RealtimeStatus {
    #[default]
    Idle,
    Joining,
    Live,
    Recovering,
    Denied,
}

/// Transport-level WebSocket status for `ApiSocket` / `RealtimeHub`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum SocketStatus {
    #[default]
    Idle,
    Connecting,
    Open,
    Error,
    Closed,
    AuthError,
}

/// Server-pushed invalidation signal from `app:changes:<account_slug>:<resource>`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum InvalidationEvent {
    Invalidate { resource: String },
    AccessRevoked { resource: String },
}

/// Typed push event from `notifications:<account_slug>`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum NotificationPushEvent {
    Joined {
        account_slug: String,
        unread_count: u64,
    },
    NewNotification {
        account_slug: String,
        id: String,
        unread_count: u64,
    },
    MarkedRead {
        account_slug: String,
        unread_count: u64,
    },
}

/// Server-pushed event from a custom product channel (`app:<name>:<subtopic>`).
#[derive(Debug, Clone, PartialEq)]
pub struct CustomChannelEvent {
    pub topic: String,
    pub event: String,
    pub payload: Value,
}

/// Errors returned by [`RealtimeHub`] and [`AccountRealtime`] subscription operations.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum RealtimeError {
    InvalidTarget(String),
    ConflictingAccountBinding { topic: String },
    NotificationAccountLimitReached { limit: usize },
    Socket(String),
}

impl fmt::Display for RealtimeError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::InvalidTarget(msg) => write!(f, "invalid realtime target: {msg}"),
            Self::ConflictingAccountBinding { topic } => {
                write!(f, "conflicting account binding for topic {topic}")
            }
            Self::NotificationAccountLimitReached { limit } => {
                write!(f, "notification subscription limit reached (max {limit})")
            }
            Self::Socket(msg) => write!(f, "realtime socket error: {msg}"),
        }
    }
}

impl std::error::Error for RealtimeError {}

/// RAII subscription handle for realtime listeners; removes the listener on drop.
pub struct RealtimeSubscription {
    unsubscribe: Option<Box<dyn FnOnce() + Send>>,
}

impl RealtimeSubscription {
    fn new(unsubscribe: impl FnOnce() + Send + 'static) -> Self {
        Self {
            unsubscribe: Some(Box::new(unsubscribe)),
        }
    }

    /// Detaches this subscription so the listener remains active for the hub's lifetime.
    pub fn detach(mut self) {
        self.unsubscribe = None;
    }
}

impl Drop for RealtimeSubscription {
    fn drop(&mut self) {
        if let Some(unsub) = self.unsubscribe.take() {
            unsub();
        }
    }
}

/// Configuration for [`RealtimeHub`] and [`ApiSocket`].
#[derive(Debug, Clone)]
pub struct ApiSocketConfig {
    pub base_url: String,
    pub socket_path: String,
    pub heartbeat_interval: Duration,
    pub reconnect_steps: Vec<Duration>,
    pub max_notification_accounts: usize,
}

impl ApiSocketConfig {
    pub fn new(base_url: impl Into<String>) -> Self {
        Self {
            base_url: base_url.into(),
            socket_path: DEFAULT_SOCKET_PATH.to_string(),
            heartbeat_interval: DEFAULT_HEARTBEAT_INTERVAL,
            reconnect_steps: RECONNECT_BACKOFF_STEPS.to_vec(),
            max_notification_accounts: DEFAULT_MAX_NOTIFICATION_ACCOUNTS,
        }
    }

    pub fn socket_path(mut self, path: impl Into<String>) -> Self {
        self.socket_path = path.into();
        self
    }

    pub fn heartbeat_interval(mut self, interval: Duration) -> Self {
        self.heartbeat_interval = interval;
        self
    }

    pub fn reconnect_steps(mut self, steps: Vec<Duration>) -> Self {
        self.reconnect_steps = steps;
        self
    }

    pub fn max_notification_accounts(mut self, limit: usize) -> Self {
        self.max_notification_accounts = limit;
        self
    }
}

/// Async factory minting a short-lived 60s Phoenix handshake token (`POST /api/v1/socket_token`).
pub type TokenFetcher = Arc<dyn Fn() -> BoxFuture<'static, Result<String, ApiError>> + Send + Sync>;

type InvalidationCallback = Arc<dyn Fn(&InvalidationEvent) + Send + Sync>;
type NotificationCallback = Arc<dyn Fn(&NotificationPushEvent) + Send + Sync>;
type CustomCallback = Arc<dyn Fn(&CustomChannelEvent) + Send + Sync>;

struct InvalidationChannel {
    account_slug: String,
    account_id: String,
    resource: String,
    join_ref: Option<String>,
    status: RealtimeStatus,
    stopped: bool,
}

struct NotificationChannel {
    account_slug: String,
    join_ref: Option<String>,
    status: RealtimeStatus,
}

struct CustomChannel {
    topic: String,
    params: Value,
    join_ref: Option<String>,
}

struct HubState {
    socket_status: SocketStatus,
    outbound_tx: Option<mpsc::UnboundedSender<PhoenixFrame>>,
    invalidation_channels: HashMap<String, InvalidationChannel>,
    notification_channels: HashMap<String, NotificationChannel>,
    notification_order: VecDeque<String>,
    custom_channels: HashMap<String, CustomChannel>,
    invalidation_listeners: HashMap<String, Vec<(u64, InvalidationCallback)>>,
    invalidation_senders: HashMap<String, broadcast::Sender<InvalidationEvent>>,
    notification_listeners: Vec<(u64, NotificationCallback)>,
    custom_listeners: HashMap<String, Vec<(u64, CustomCallback)>>,
    account_status_override: HashMap<String, RealtimeStatus>,
}

impl HubState {
    fn new() -> Self {
        Self {
            socket_status: SocketStatus::Idle,
            outbound_tx: None,
            invalidation_channels: HashMap::new(),
            notification_channels: HashMap::new(),
            notification_order: VecDeque::new(),
            custom_channels: HashMap::new(),
            invalidation_listeners: HashMap::new(),
            invalidation_senders: HashMap::new(),
            notification_listeners: Vec::new(),
            custom_listeners: HashMap::new(),
            account_status_override: HashMap::new(),
        }
    }

    fn send_outbound(&self, frame: PhoenixFrame) {
        if self.socket_status == SocketStatus::Open
            && let Some(tx) = &self.outbound_tx
        {
            let _ = tx.send(frame);
        }
    }
}

struct RealtimeHubInner {
    config: ApiSocketConfig,
    next_ref: AtomicU64,
    next_listener_id: AtomicU64,
    notification_tx: broadcast::Sender<NotificationPushEvent>,
    state: Mutex<HubState>,
}

/// App-level shared Phoenix Channels connection manager.
///
/// Supports live `tokio-tungstenite` WebSocket transport via [`RealtimeHub::connect`]
/// as well as deterministic in-memory frame and event injection for headless tests.
#[derive(Clone)]
pub struct RealtimeHub {
    inner: Arc<RealtimeHubInner>,
}

impl Default for RealtimeHub {
    fn default() -> Self {
        Self::in_memory()
    }
}

impl RealtimeHub {
    pub fn new(config: ApiSocketConfig) -> Self {
        let (notification_tx, _) = broadcast::channel(BROADCAST_CAPACITY);
        Self {
            inner: Arc::new(RealtimeHubInner {
                config,
                next_ref: AtomicU64::new(1),
                next_listener_id: AtomicU64::new(1),
                notification_tx,
                state: Mutex::new(HubState::new()),
            }),
        }
    }

    /// Creates an in-memory hub suitable for unit and headless GPUI tests.
    pub fn in_memory() -> Self {
        Self::new(ApiSocketConfig::new("https://app.goodbase.test"))
    }

    /// Creates an in-memory hub with a custom notification account cap.
    pub fn in_memory_with_max_notifications(limit: usize) -> Self {
        Self::new(
            ApiSocketConfig::new("https://app.goodbase.test").max_notification_accounts(limit),
        )
    }

    pub fn config(&self) -> &ApiSocketConfig {
        &self.inner.config
    }

    pub fn next_ref(&self) -> String {
        self.inner
            .next_ref
            .fetch_add(1, Ordering::Relaxed)
            .to_string()
    }

    pub fn socket_status(&self) -> SocketStatus {
        self.inner
            .state
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .socket_status
    }

    /// Updates transport socket status and propagates transitions to active invalidation channels.
    pub fn set_socket_status(&self, status: SocketStatus) {
        let mut revoked_dispatches: Vec<(String, InvalidationEvent)> = Vec::new();
        {
            let mut state = self.inner.state.lock().unwrap_or_else(|e| e.into_inner());
            state.socket_status = status;
            match status {
                SocketStatus::AuthError => {
                    for channel in state.invalidation_channels.values_mut() {
                        if !channel.stopped {
                            channel.stopped = true;
                            channel.status = RealtimeStatus::Denied;
                            revoked_dispatches.push((
                                channel.account_slug.clone(),
                                InvalidationEvent::AccessRevoked {
                                    resource: channel.resource.clone(),
                                },
                            ));
                        }
                    }
                }
                SocketStatus::Closed => {
                    for channel in state.invalidation_channels.values_mut() {
                        if !channel.stopped {
                            channel.status = RealtimeStatus::Idle;
                        }
                    }
                }
                SocketStatus::Connecting | SocketStatus::Error => {
                    for channel in state.invalidation_channels.values_mut() {
                        if !channel.stopped && channel.status != RealtimeStatus::Idle {
                            channel.status = RealtimeStatus::Recovering;
                        }
                    }
                }
                SocketStatus::Idle | SocketStatus::Open => {}
            }
        }
        for (slug, event) in revoked_dispatches {
            self.dispatch_invalidation(&slug, event);
        }
    }

    /// Returns a cloneable [`AccountRealtime`] handle bound to one account.
    pub fn account(
        &self,
        account_slug: impl Into<String>,
        account_id: impl Into<String>,
    ) -> AccountRealtime {
        AccountRealtime::for_account(self.clone(), account_slug, account_id)
    }

    /// Spawns a live `tokio-tungstenite` [`ApiSocket`] connection loop on the shared Tokio runtime.
    pub fn connect(&self, fetch_token: TokenFetcher) -> ApiSocket {
        let (outbound_tx, outbound_rx) = mpsc::unbounded_channel();
        {
            let mut state = self.inner.state.lock().unwrap_or_else(|e| e.into_inner());
            state.outbound_tx = Some(outbound_tx);
            state.socket_status = SocketStatus::Connecting;
        }
        let (shutdown_tx, shutdown_rx) = watch::channel(false);
        let hub = self.clone();
        let task = crate::shared_tokio_handle().spawn(run_socket_loop(
            hub,
            fetch_token,
            outbound_rx,
            shutdown_rx,
        ));
        ApiSocket {
            hub: self.clone(),
            shutdown_tx,
            task: Some(task),
        }
    }

    /// Subscribes to `app:changes:<account_slug>:<resource>` with `{ "v": 1, "account_id": account_id }`.
    pub fn subscribe_invalidation(
        &self,
        account_slug: &str,
        account_id: &str,
        resource: &str,
    ) -> Result<PhoenixFrame, RealtimeError> {
        if account_id.trim().is_empty() {
            return Err(RealtimeError::InvalidTarget(
                "account_id must not be empty".to_string(),
            ));
        }
        let topic =
            invalidation_topic(account_slug, resource).map_err(RealtimeError::InvalidTarget)?;

        let mut state = self.inner.state.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(existing) = state.invalidation_channels.get(&topic)
            && existing.account_id != account_id
        {
            return Err(RealtimeError::ConflictingAccountBinding { topic });
        }

        let join_ref = self.next_ref();
        let msg_ref = self.next_ref();
        let frame = PhoenixFrame::phx_join(
            join_ref.clone(),
            msg_ref,
            topic.clone(),
            json!({ "v": 1, "account_id": account_id }),
        );
        state.invalidation_channels.insert(
            topic,
            InvalidationChannel {
                account_slug: account_slug.to_string(),
                account_id: account_id.to_string(),
                resource: resource.to_string(),
                join_ref: Some(join_ref),
                status: RealtimeStatus::Joining,
                stopped: false,
            },
        );
        state.send_outbound(frame.clone());
        Ok(frame)
    }

    /// Leaves an `app:changes:<account_slug>:<resource>` subscription.
    pub fn unsubscribe_invalidation(
        &self,
        account_slug: &str,
        resource: &str,
    ) -> Option<PhoenixFrame> {
        let topic = invalidation_topic(account_slug, resource).ok()?;
        let mut state = self.inner.state.lock().unwrap_or_else(|e| e.into_inner());
        let removed = state.invalidation_channels.remove(&topic)?;
        let frame = PhoenixFrame::phx_leave(removed.join_ref, self.next_ref(), topic);
        state.send_outbound(frame.clone());
        Some(frame)
    }

    pub fn invalidation_status(&self, account_slug: &str, resource: &str) -> RealtimeStatus {
        let Ok(topic) = invalidation_topic(account_slug, resource) else {
            return RealtimeStatus::Idle;
        };
        let state = self.inner.state.lock().unwrap_or_else(|e| e.into_inner());
        state
            .invalidation_channels
            .get(&topic)
            .map_or(RealtimeStatus::Idle, |ch| ch.status)
    }

    pub fn is_invalidation_stopped(&self, account_slug: &str, resource: &str) -> bool {
        let Ok(topic) = invalidation_topic(account_slug, resource) else {
            return false;
        };
        let state = self.inner.state.lock().unwrap_or_else(|e| e.into_inner());
        state
            .invalidation_channels
            .get(&topic)
            .is_some_and(|ch| ch.stopped)
    }

    /// Subscribes to `notifications:<account_slug>`, enforcing `max_notification_accounts`.
    pub fn subscribe_notifications(
        &self,
        account_slug: &str,
    ) -> Result<PhoenixFrame, RealtimeError> {
        let topic = notification_topic(account_slug).map_err(RealtimeError::InvalidTarget)?;
        let limit = self.inner.config.max_notification_accounts;
        let mut state = self.inner.state.lock().unwrap_or_else(|e| e.into_inner());

        if let Some(existing) = state.notification_channels.get(&topic) {
            let join_ref = existing.join_ref.clone().unwrap_or_else(|| self.next_ref());
            let frame = PhoenixFrame::phx_join(join_ref, self.next_ref(), topic, json!({}));
            return Ok(frame);
        }

        if state.notification_channels.len() >= limit {
            return Err(RealtimeError::NotificationAccountLimitReached { limit });
        }

        let join_ref = self.next_ref();
        let frame =
            PhoenixFrame::phx_join(join_ref.clone(), self.next_ref(), topic.clone(), json!({}));
        state.notification_channels.insert(
            topic,
            NotificationChannel {
                account_slug: account_slug.to_string(),
                join_ref: Some(join_ref),
                status: RealtimeStatus::Joining,
            },
        );
        state.notification_order.push_back(account_slug.to_string());
        state.send_outbound(frame.clone());
        Ok(frame)
    }

    /// Unsubscribes from `notifications:<account_slug>` and frees its bounded cap slot.
    pub fn unsubscribe_notifications(&self, account_slug: &str) -> Option<PhoenixFrame> {
        let topic = notification_topic(account_slug).ok()?;
        let mut state = self.inner.state.lock().unwrap_or_else(|e| e.into_inner());
        let removed = state.notification_channels.remove(&topic)?;
        state.notification_order.retain(|slug| slug != account_slug);
        let frame = PhoenixFrame::phx_leave(removed.join_ref, self.next_ref(), topic);
        state.send_outbound(frame.clone());
        Some(frame)
    }

    /// Returns currently subscribed notification account slugs in subscription order.
    pub fn notification_accounts(&self) -> Vec<String> {
        let state = self.inner.state.lock().unwrap_or_else(|e| e.into_inner());
        state.notification_order.iter().cloned().collect()
    }

    /// Returns the join status of `notifications:<account_slug>`.
    pub fn notification_status(&self, account_slug: &str) -> RealtimeStatus {
        let Ok(topic) = notification_topic(account_slug) else {
            return RealtimeStatus::Idle;
        };
        let state = self.inner.state.lock().unwrap_or_else(|e| e.into_inner());
        state
            .notification_channels
            .get(&topic)
            .map_or(RealtimeStatus::Idle, |ch| ch.status)
    }

    /// Subscribes to a custom product channel (`app:<name>:<subtopic>`).
    pub fn subscribe_custom_channel(
        &self,
        topic: impl Into<String>,
        params: Value,
    ) -> PhoenixFrame {
        let topic = topic.into();
        let join_ref = self.next_ref();
        let frame = PhoenixFrame::phx_join(
            join_ref.clone(),
            self.next_ref(),
            topic.clone(),
            params.clone(),
        );
        let mut state = self.inner.state.lock().unwrap_or_else(|e| e.into_inner());
        state.custom_channels.insert(
            topic.clone(),
            CustomChannel {
                topic,
                params,
                join_ref: Some(join_ref),
            },
        );
        state.send_outbound(frame.clone());
        frame
    }

    /// Unsubscribes from a custom product channel.
    pub fn unsubscribe_custom_channel(&self, topic: &str) -> Option<PhoenixFrame> {
        let mut state = self.inner.state.lock().unwrap_or_else(|e| e.into_inner());
        let removed = state.custom_channels.remove(topic)?;
        let frame = PhoenixFrame::phx_leave(removed.join_ref, self.next_ref(), removed.topic);
        state.send_outbound(frame.clone());
        Some(frame)
    }

    /// Subscribes to the broadcast stream of [`NotificationPushEvent`] across all joined accounts.
    pub fn subscribe_notification_events(&self) -> broadcast::Receiver<NotificationPushEvent> {
        self.inner.notification_tx.subscribe()
    }

    /// Registers a callback invoked on every [`NotificationPushEvent`].
    pub fn on_notification<F>(&self, callback: F) -> RealtimeSubscription
    where
        F: Fn(&NotificationPushEvent) + Send + Sync + 'static,
    {
        let id = self.inner.next_listener_id.fetch_add(1, Ordering::Relaxed);
        {
            let mut state = self.inner.state.lock().unwrap_or_else(|e| e.into_inner());
            state.notification_listeners.push((id, Arc::new(callback)));
        }
        let inner = Arc::clone(&self.inner);
        RealtimeSubscription::new(move || {
            let mut state = inner.state.lock().unwrap_or_else(|e| e.into_inner());
            state.notification_listeners.retain(|(lid, _)| *lid != id);
        })
    }

    /// Builds fresh `phx_join` frames for all non-stopped subscriptions (used on socket open/reconnect).
    pub fn pending_join_frames(&self) -> Vec<PhoenixFrame> {
        let mut state = self.inner.state.lock().unwrap_or_else(|e| e.into_inner());
        self.collect_pending_join_frames(&mut state)
    }

    fn open_and_drain_pending_joins(
        &self,
        outbound_rx: &mut mpsc::UnboundedReceiver<PhoenixFrame>,
    ) -> Option<Vec<PhoenixFrame>> {
        let mut state = self.inner.state.lock().unwrap_or_else(|e| e.into_inner());
        if outbound_rx.is_closed() {
            return None;
        }
        state.socket_status = SocketStatus::Open;
        while outbound_rx.try_recv().is_ok() {}
        Some(self.collect_pending_join_frames(&mut state))
    }

    fn collect_pending_join_frames(&self, state: &mut HubState) -> Vec<PhoenixFrame> {
        let mut frames = Vec::new();

        for (topic, channel) in &mut state.invalidation_channels {
            if channel.stopped {
                continue;
            }
            let join_ref = self.next_ref();
            channel.join_ref = Some(join_ref.clone());
            channel.status = RealtimeStatus::Joining;
            frames.push(PhoenixFrame::phx_join(
                join_ref,
                self.next_ref(),
                topic.clone(),
                json!({ "v": 1, "account_id": channel.account_id }),
            ));
        }

        for (topic, channel) in &mut state.notification_channels {
            let join_ref = self.next_ref();
            channel.join_ref = Some(join_ref.clone());
            channel.status = RealtimeStatus::Joining;
            frames.push(PhoenixFrame::phx_join(
                join_ref,
                self.next_ref(),
                topic.clone(),
                json!({}),
            ));
        }

        for channel in state.custom_channels.values_mut() {
            let join_ref = self.next_ref();
            channel.join_ref = Some(join_ref.clone());
            frames.push(PhoenixFrame::phx_join(
                join_ref,
                self.next_ref(),
                channel.topic.clone(),
                channel.params.clone(),
            ));
        }

        frames
    }

    /// Processes an inbound [`PhoenixFrame`], updating channel states, emitting typed events,
    /// and returning any outbound control frames (such as `phx_leave` on terminal denial).
    pub fn handle_incoming_frame(&self, frame: PhoenixFrame) -> Vec<PhoenixFrame> {
        if frame.topic == "phoenix" {
            return Vec::new();
        }
        if parse_invalidation_topic(&frame.topic).is_some() {
            return self.handle_invalidation_frame(frame);
        }
        if parse_notification_topic(&frame.topic).is_some() {
            self.handle_notification_frame(frame);
            return Vec::new();
        }
        self.handle_custom_frame(frame);
        Vec::new()
    }

    /// Injects an inbound [`PhoenixFrame`] directly into the hub state machine (for tests).
    pub fn inject_frame(&self, frame: PhoenixFrame) -> Vec<PhoenixFrame> {
        self.handle_incoming_frame(frame)
    }

    /// Directly injects an [`InvalidationEvent`] for `account_slug` without a WebSocket.
    pub fn inject_invalidation(&self, account_slug: &str, event: InvalidationEvent) {
        {
            let mut state = self.inner.state.lock().unwrap_or_else(|e| e.into_inner());
            let resource = match &event {
                InvalidationEvent::Invalidate { resource }
                | InvalidationEvent::AccessRevoked { resource } => resource,
            };
            if let Ok(topic) = invalidation_topic(account_slug, resource)
                && let Some(channel) = state.invalidation_channels.get_mut(&topic)
            {
                match &event {
                    InvalidationEvent::Invalidate { .. } => {
                        channel.status = RealtimeStatus::Live;
                    }
                    InvalidationEvent::AccessRevoked { .. } => {
                        channel.status = RealtimeStatus::Denied;
                        channel.stopped = true;
                    }
                }
            }
        }
        self.dispatch_invalidation(account_slug, event);
    }

    /// Directly injects a [`NotificationPushEvent`] without a WebSocket.
    pub fn inject_notification(&self, event: NotificationPushEvent) {
        self.dispatch_notification(event);
    }

    fn handle_invalidation_frame(&self, frame: PhoenixFrame) -> Vec<PhoenixFrame> {
        let mut outbound = Vec::new();
        let mut emit: Option<(String, InvalidationEvent)> = None;

        {
            let mut state = self.inner.state.lock().unwrap_or_else(|e| e.into_inner());
            let Some(channel) = state.invalidation_channels.get_mut(&frame.topic) else {
                return outbound;
            };
            if channel.stopped {
                return outbound;
            }
            if let (Some(incoming_ref), Some(active_ref)) = (&frame.join_ref, &channel.join_ref)
                && incoming_ref != active_ref
            {
                return outbound;
            }

            let account_slug = channel.account_slug.clone();
            let resource = channel.resource.clone();

            match &frame.event {
                PhoenixEvent::PhxReply => {
                    if let Some(reply) = frame.as_reply() {
                        match reply.status {
                            ReplyStatus::Ok => match validate_invalidation_payload(&reply.response)
                            {
                                InvalidationPayloadCheck::Valid => {
                                    channel.status = RealtimeStatus::Live;
                                    emit = Some((
                                        account_slug,
                                        InvalidationEvent::Invalidate { resource },
                                    ));
                                }
                                InvalidationPayloadCheck::UnsupportedVersion => {
                                    channel.status = RealtimeStatus::Denied;
                                    channel.stopped = true;
                                    outbound.push(PhoenixFrame::phx_leave(
                                        channel.join_ref.clone(),
                                        self.next_ref(),
                                        frame.topic.clone(),
                                    ));
                                }
                                InvalidationPayloadCheck::Malformed => {
                                    channel.status = RealtimeStatus::Recovering;
                                    emit = Some((
                                        account_slug,
                                        InvalidationEvent::Invalidate { resource },
                                    ));
                                }
                            },
                            ReplyStatus::Error => match reply.error_reason() {
                                Some("not_found") | Some("insufficient_scope") => {
                                    channel.status = RealtimeStatus::Denied;
                                    channel.stopped = true;
                                    outbound.push(PhoenixFrame::phx_leave(
                                        channel.join_ref.clone(),
                                        self.next_ref(),
                                        frame.topic.clone(),
                                    ));
                                    emit = Some((
                                        account_slug,
                                        InvalidationEvent::AccessRevoked { resource },
                                    ));
                                }
                                Some("unsupported_version") => {
                                    channel.status = RealtimeStatus::Denied;
                                    channel.stopped = true;
                                    outbound.push(PhoenixFrame::phx_leave(
                                        channel.join_ref.clone(),
                                        self.next_ref(),
                                        frame.topic.clone(),
                                    ));
                                }
                                _ => {
                                    channel.status = RealtimeStatus::Recovering;
                                }
                            },
                            ReplyStatus::Other(_) => {
                                channel.status = RealtimeStatus::Recovering;
                            }
                        }
                    }
                }
                PhoenixEvent::Invalidate => match validate_invalidation_payload(&frame.payload) {
                    InvalidationPayloadCheck::Valid => {
                        channel.status = RealtimeStatus::Live;
                        emit = Some((account_slug, InvalidationEvent::Invalidate { resource }));
                    }
                    InvalidationPayloadCheck::UnsupportedVersion => {
                        channel.status = RealtimeStatus::Denied;
                        channel.stopped = true;
                        outbound.push(PhoenixFrame::phx_leave(
                            channel.join_ref.clone(),
                            self.next_ref(),
                            frame.topic.clone(),
                        ));
                    }
                    InvalidationPayloadCheck::Malformed => {
                        channel.status = RealtimeStatus::Recovering;
                        emit = Some((account_slug, InvalidationEvent::Invalidate { resource }));
                    }
                },
                PhoenixEvent::AccessRevoked => {
                    channel.status = RealtimeStatus::Denied;
                    channel.stopped = true;
                    outbound.push(PhoenixFrame::phx_leave(
                        channel.join_ref.clone(),
                        self.next_ref(),
                        frame.topic.clone(),
                    ));
                    emit = Some((account_slug, InvalidationEvent::AccessRevoked { resource }));
                }
                PhoenixEvent::PhxError | PhoenixEvent::PhxClose => {
                    channel.status = RealtimeStatus::Recovering;
                }
                _ => {}
            }
        }

        if let Some((slug, event)) = emit {
            self.dispatch_invalidation(&slug, event);
        }
        outbound
    }

    fn handle_notification_frame(&self, frame: PhoenixFrame) {
        let mut emit: Option<NotificationPushEvent> = None;

        {
            let mut state = self.inner.state.lock().unwrap_or_else(|e| e.into_inner());
            let Some(channel) = state.notification_channels.get_mut(&frame.topic) else {
                return;
            };
            if let (Some(incoming_ref), Some(active_ref)) = (&frame.join_ref, &channel.join_ref)
                && incoming_ref != active_ref
            {
                return;
            }
            let account_slug = channel.account_slug.clone();

            match &frame.event {
                PhoenixEvent::PhxReply => {
                    if let Some(reply) = frame.as_reply() {
                        match reply.status {
                            ReplyStatus::Ok => {
                                channel.status = RealtimeStatus::Live;
                                if let Some(unread_count) =
                                    reply.response.get("unread_count").and_then(Value::as_u64)
                                {
                                    emit = Some(NotificationPushEvent::Joined {
                                        account_slug,
                                        unread_count,
                                    });
                                }
                            }
                            ReplyStatus::Error => {
                                channel.status = match reply.error_reason() {
                                    Some("not_found") | Some("insufficient_scope") => {
                                        RealtimeStatus::Denied
                                    }
                                    _ => RealtimeStatus::Recovering,
                                };
                            }
                            ReplyStatus::Other(_) => {
                                channel.status = RealtimeStatus::Recovering;
                            }
                        }
                    }
                }
                PhoenixEvent::Notification => {
                    let id = frame.payload.get("id").and_then(|v| match v {
                        Value::String(s) => Some(s.clone()),
                        Value::Number(n) => Some(n.to_string()),
                        _ => None,
                    });
                    let unread_count = frame.payload.get("unread_count").and_then(Value::as_u64);
                    if let (Some(id), Some(unread_count)) = (id, unread_count) {
                        emit = Some(NotificationPushEvent::NewNotification {
                            account_slug,
                            id,
                            unread_count,
                        });
                    }
                }
                PhoenixEvent::NotificationsMarked => {
                    if let Some(unread_count) =
                        frame.payload.get("unread_count").and_then(Value::as_u64)
                    {
                        emit = Some(NotificationPushEvent::MarkedRead {
                            account_slug,
                            unread_count,
                        });
                    }
                }
                PhoenixEvent::PhxError | PhoenixEvent::PhxClose => {
                    channel.status = RealtimeStatus::Recovering;
                }
                _ => {}
            }
        }

        if let Some(event) = emit {
            self.dispatch_notification(event);
        }
    }

    fn handle_custom_frame(&self, frame: PhoenixFrame) {
        if matches!(
            frame.event,
            PhoenixEvent::PhxReply
                | PhoenixEvent::PhxJoin
                | PhoenixEvent::PhxLeave
                | PhoenixEvent::PhxError
                | PhoenixEvent::PhxClose
                | PhoenixEvent::Heartbeat
        ) {
            return;
        }
        let custom_event = CustomChannelEvent {
            topic: frame.topic.clone(),
            event: frame.event.as_str().to_string(),
            payload: frame.payload,
        };
        let listeners: Vec<CustomCallback> = {
            let state = self.inner.state.lock().unwrap_or_else(|e| e.into_inner());
            state
                .custom_listeners
                .get(&custom_event.topic)
                .map(|list| list.iter().map(|(_, cb)| Arc::clone(cb)).collect())
                .unwrap_or_default()
        };
        for cb in listeners {
            cb(&custom_event);
        }
    }

    fn dispatch_invalidation(&self, account_slug: &str, event: InvalidationEvent) {
        let (listeners, sender) = {
            let state = self.inner.state.lock().unwrap_or_else(|e| e.into_inner());
            let listeners: Vec<InvalidationCallback> = state
                .invalidation_listeners
                .get(account_slug)
                .map(|list| list.iter().map(|(_, cb)| Arc::clone(cb)).collect())
                .unwrap_or_default();
            let sender = state.invalidation_senders.get(account_slug).cloned();
            (listeners, sender)
        };
        if let Some(tx) = sender {
            let _ = tx.send(event.clone());
        }
        for cb in listeners {
            cb(&event);
        }
    }

    fn dispatch_notification(&self, event: NotificationPushEvent) {
        let _ = self.inner.notification_tx.send(event.clone());
        let listeners: Vec<NotificationCallback> = {
            let state = self.inner.state.lock().unwrap_or_else(|e| e.into_inner());
            state
                .notification_listeners
                .iter()
                .map(|(_, cb)| Arc::clone(cb))
                .collect()
        };
        for cb in listeners {
            cb(&event);
        }
    }

    fn account_status(&self, account_slug: &str) -> RealtimeStatus {
        let state = self.inner.state.lock().unwrap_or_else(|e| e.into_inner());
        let mut best: Option<RealtimeStatus> = None;
        for channel in state.invalidation_channels.values() {
            if channel.account_slug != account_slug {
                continue;
            }
            best = Some(match (best, channel.status) {
                (Some(RealtimeStatus::Denied), _) | (_, RealtimeStatus::Denied) => {
                    RealtimeStatus::Denied
                }
                (Some(RealtimeStatus::Recovering), _) | (_, RealtimeStatus::Recovering) => {
                    RealtimeStatus::Recovering
                }
                (Some(RealtimeStatus::Live), _) | (_, RealtimeStatus::Live) => RealtimeStatus::Live,
                (Some(RealtimeStatus::Joining), _) | (_, RealtimeStatus::Joining) => {
                    RealtimeStatus::Joining
                }
                _ => RealtimeStatus::Idle,
            });
        }
        best.or_else(|| state.account_status_override.get(account_slug).copied())
            .unwrap_or(RealtimeStatus::Idle)
    }
}

/// Active `tokio-tungstenite` WebSocket handle for a [`RealtimeHub`].
pub struct ApiSocket {
    hub: RealtimeHub,
    shutdown_tx: watch::Sender<bool>,
    task: Option<JoinHandle<()>>,
}

impl ApiSocket {
    pub fn hub(&self) -> &RealtimeHub {
        &self.hub
    }

    pub fn status(&self) -> SocketStatus {
        self.hub.socket_status()
    }

    /// Gracefully closes the WebSocket connection and stops reconnect attempts.
    pub fn disconnect(&mut self) {
        let _ = self.shutdown_tx.send(true);
        if let Some(handle) = self.task.take() {
            handle.abort();
        }
        self.hub.set_socket_status(SocketStatus::Closed);
    }
}

impl Drop for ApiSocket {
    fn drop(&mut self) {
        let _ = self.shutdown_tx.send(true);
        if let Some(handle) = self.task.take() {
            handle.abort();
        }
    }
}

fn is_matching_heartbeat_reply(frame: &PhoenixFrame, pending_ref: Option<&str>) -> bool {
    frame.topic == "phoenix"
        && frame.event == PhoenixEvent::PhxReply
        && pending_ref.is_some()
        && frame.msg_ref.as_deref() == pending_ref
}

async fn run_socket_loop(
    hub: RealtimeHub,
    fetch_token: TokenFetcher,
    mut outbound_rx: mpsc::UnboundedReceiver<PhoenixFrame>,
    mut shutdown_rx: watch::Receiver<bool>,
) {
    let mut attempt: usize = 0;

    loop {
        if outbound_rx.is_closed() {
            return;
        }
        if *shutdown_rx.borrow() {
            hub.set_socket_status(SocketStatus::Closed);
            break;
        }

        hub.set_socket_status(SocketStatus::Connecting);
        let token = match fetch_token().await {
            Ok(tok) => tok,
            Err(ApiError::Unauthorized | ApiError::Forbidden(_)) => {
                if outbound_rx.is_closed() {
                    return;
                }
                hub.set_socket_status(SocketStatus::AuthError);
                break;
            }
            Err(_) => {
                if outbound_rx.is_closed() {
                    return;
                }
                attempt += 1;
                hub.set_socket_status(SocketStatus::Error);
                let delay = reconnect_delay_for_steps(&hub.inner.config.reconnect_steps, attempt);
                tokio::select! {
                    _ = shutdown_rx.changed() => break,
                    _ = tokio::time::sleep(delay) => continue,
                }
            }
        };

        let ws_url = match to_websocket_url_with_token(
            &hub.inner.config.base_url,
            &hub.inner.config.socket_path,
            &token,
        ) {
            Ok(url) => url,
            Err(_) => {
                if outbound_rx.is_closed() {
                    return;
                }
                hub.set_socket_status(SocketStatus::Error);
                break;
            }
        };

        let connection = tokio::select! {
            _ = shutdown_rx.changed() => break,
            res = tokio::time::timeout(CONNECT_TIMEOUT, connect_async(&ws_url)) => res,
        };

        let Ok(Ok((ws_stream, _response))) = connection else {
            if outbound_rx.is_closed() {
                return;
            }
            attempt += 1;
            hub.set_socket_status(SocketStatus::Error);
            let delay = reconnect_delay_for_steps(&hub.inner.config.reconnect_steps, attempt);
            tokio::select! {
                _ = shutdown_rx.changed() => break,
                _ = tokio::time::sleep(delay) => continue,
            }
        };

        attempt = 0;
        let (mut write, mut read) = ws_stream.split();

        let Some(join_frames) = hub.open_and_drain_pending_joins(&mut outbound_rx) else {
            let _ = write.send(Message::Close(None)).await;
            return;
        };

        let mut join_failed = false;
        for frame in join_frames {
            if let Ok(encoded) = frame.encode()
                && write.send(Message::Text(encoded.into())).await.is_err()
            {
                join_failed = true;
                break;
            }
        }
        if join_failed {
            if outbound_rx.is_closed() {
                return;
            }
            attempt += 1;
            hub.set_socket_status(SocketStatus::Error);
            let delay = reconnect_delay_for_steps(&hub.inner.config.reconnect_steps, attempt);
            tokio::select! {
                _ = shutdown_rx.changed() => break,
                _ = tokio::time::sleep(delay) => continue,
            }
        }

        let hb_interval = hub.inner.config.heartbeat_interval;
        let mut heartbeat =
            tokio::time::interval_at(tokio::time::Instant::now() + hb_interval, hb_interval);
        heartbeat.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
        let mut pending_heartbeat_ref: Option<String> = None;

        'conn: loop {
            tokio::select! {
                _ = shutdown_rx.changed() => {
                    let _ = write.send(Message::Close(None)).await;
                    hub.set_socket_status(SocketStatus::Closed);
                    return;
                }
                _ = heartbeat.tick() => {
                    if pending_heartbeat_ref.is_some() {
                        let _ = write.send(Message::Close(None)).await;
                        break 'conn;
                    }
                    let hb_ref = hub.next_ref();
                    let hb = PhoenixFrame::heartbeat(hb_ref.clone());
                    if let Ok(encoded) = hb.encode()
                        && write.send(Message::Text(encoded.into())).await.is_err()
                    {
                        break 'conn;
                    }
                    pending_heartbeat_ref = Some(hb_ref);
                }
                maybe_outbound = outbound_rx.recv() => {
                    let Some(frame) = maybe_outbound else {
                        let _ = write.send(Message::Close(None)).await;
                        return;
                    };
                    if let Ok(encoded) = frame.encode()
                        && write.send(Message::Text(encoded.into())).await.is_err()
                    {
                        break 'conn;
                    }
                }
                maybe_inbound = read.next() => {
                    match maybe_inbound {
                        Some(Ok(Message::Text(text))) => {
                            if let Ok(frame) = PhoenixFrame::decode(text.as_str()) {
                                if is_matching_heartbeat_reply(
                                    &frame,
                                    pending_heartbeat_ref.as_deref(),
                                ) {
                                    pending_heartbeat_ref = None;
                                }
                                let replies = hub.handle_incoming_frame(frame);
                                for reply in replies {
                                    if let Ok(encoded) = reply.encode()
                                        && write.send(Message::Text(encoded.into())).await.is_err()
                                    {
                                        break 'conn;
                                    }
                                }
                            }
                        }
                        Some(Ok(Message::Ping(payload))) => {
                            if write.send(Message::Pong(payload)).await.is_err() {
                                break 'conn;
                            }
                        }
                        Some(Ok(Message::Close(_))) | None | Some(Err(_)) => break 'conn,
                        Some(Ok(_)) => {}
                    }
                }
            }
        }

        if outbound_rx.is_closed() {
            return;
        }
        if *shutdown_rx.borrow() {
            hub.set_socket_status(SocketStatus::Closed);
            break;
        }

        attempt += 1;
        hub.set_socket_status(SocketStatus::Connecting);
        let delay = reconnect_delay_for_steps(&hub.inner.config.reconnect_steps, attempt);
        tokio::select! {
            _ = shutdown_rx.changed() => {
                hub.set_socket_status(SocketStatus::Closed);
                break;
            }
            _ = tokio::time::sleep(delay) => {}
        }
    }
}

/// Cloneable handle to one account's realtime subscriptions.
#[derive(Clone)]
pub struct AccountRealtime {
    hub: RealtimeHub,
    account_slug: String,
    account_id: String,
}

impl Default for AccountRealtime {
    fn default() -> Self {
        Self::new()
    }
}

impl AccountRealtime {
    /// Creates an in-memory standalone realtime handle (Phase 0 compatible).
    pub fn new() -> Self {
        Self::in_memory("default", "acc_default")
    }

    /// Creates an in-memory account realtime handle bound to `account_slug` and `account_id`.
    pub fn in_memory(account_slug: impl Into<String>, account_id: impl Into<String>) -> Self {
        Self::for_account(RealtimeHub::in_memory(), account_slug, account_id)
    }

    /// Creates an account realtime handle backed by a shared [`RealtimeHub`].
    pub fn for_account(
        hub: RealtimeHub,
        account_slug: impl Into<String>,
        account_id: impl Into<String>,
    ) -> Self {
        Self {
            hub,
            account_slug: account_slug.into(),
            account_id: account_id.into(),
        }
    }

    pub fn account_slug(&self) -> &str {
        &self.account_slug
    }

    pub fn account_id(&self) -> &str {
        &self.account_id
    }

    pub fn hub(&self) -> &RealtimeHub {
        &self.hub
    }

    pub fn status(&self) -> RealtimeStatus {
        self.hub.account_status(&self.account_slug)
    }

    /// Overrides the reported status when no invalidation channels are joined (useful in tests).
    pub fn set_status(&self, status: RealtimeStatus) {
        let mut state = self
            .hub
            .inner
            .state
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        state
            .account_status_override
            .insert(self.account_slug.clone(), status);
    }

    /// Subscribes to `app:changes:<account_slug>:<resource>` for this account.
    pub fn watch_resource(&self, resource: &str) -> Result<PhoenixFrame, RealtimeError> {
        self.hub
            .subscribe_invalidation(&self.account_slug, &self.account_id, resource)
    }

    /// Unsubscribes from `app:changes:<account_slug>:<resource>` for this account.
    pub fn unwatch_resource(&self, resource: &str) -> Option<PhoenixFrame> {
        self.hub
            .unsubscribe_invalidation(&self.account_slug, resource)
    }

    /// Returns the status of one resource invalidation channel on this account.
    pub fn resource_status(&self, resource: &str) -> RealtimeStatus {
        self.hub.invalidation_status(&self.account_slug, resource)
    }

    /// Registers a listener for invalidation events belonging to this account.
    pub fn on_invalidation<F>(&self, callback: F) -> RealtimeSubscription
    where
        F: Fn(&InvalidationEvent) + Send + Sync + 'static,
    {
        let id = self
            .hub
            .inner
            .next_listener_id
            .fetch_add(1, Ordering::Relaxed);
        let slug = self.account_slug.clone();
        {
            let mut state = self
                .hub
                .inner
                .state
                .lock()
                .unwrap_or_else(|e| e.into_inner());
            state
                .invalidation_listeners
                .entry(slug.clone())
                .or_default()
                .push((id, Arc::new(callback)));
        }
        let inner = Arc::clone(&self.hub.inner);
        RealtimeSubscription::new(move || {
            let mut state = inner.state.lock().unwrap_or_else(|e| e.into_inner());
            if let Some(list) = state.invalidation_listeners.get_mut(&slug) {
                list.retain(|(lid, _)| *lid != id);
            }
        })
    }

    /// Subscribes to an async broadcast stream of [`InvalidationEvent`]s for this account.
    pub fn subscribe_invalidations(&self) -> broadcast::Receiver<InvalidationEvent> {
        let mut state = self
            .hub
            .inner
            .state
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        state
            .invalidation_senders
            .entry(self.account_slug.clone())
            .or_insert_with(|| broadcast::channel(BROADCAST_CAPACITY).0)
            .subscribe()
    }

    /// Registers a listener for events on a custom product channel topic.
    pub fn on_custom_event<F>(&self, topic: impl Into<String>, callback: F) -> RealtimeSubscription
    where
        F: Fn(&CustomChannelEvent) + Send + Sync + 'static,
    {
        let id = self
            .hub
            .inner
            .next_listener_id
            .fetch_add(1, Ordering::Relaxed);
        let topic = topic.into();
        {
            let mut state = self
                .hub
                .inner
                .state
                .lock()
                .unwrap_or_else(|e| e.into_inner());
            state
                .custom_listeners
                .entry(topic.clone())
                .or_default()
                .push((id, Arc::new(callback)));
        }
        let inner = Arc::clone(&self.hub.inner);
        RealtimeSubscription::new(move || {
            let mut state = inner.state.lock().unwrap_or_else(|e| e.into_inner());
            if let Some(list) = state.custom_listeners.get_mut(&topic) {
                list.retain(|(lid, _)| *lid != id);
            }
        })
    }

    /// Injects an [`InvalidationEvent`] for this account in headless tests.
    pub fn inject_invalidation(&self, event: InvalidationEvent) {
        self.hub.inject_invalidation(&self.account_slug, event);
    }

    /// Injects a raw [`PhoenixFrame`] through the underlying hub (for headless tests).
    pub fn inject_frame(&self, frame: PhoenixFrame) -> Vec<PhoenixFrame> {
        self.hub.inject_frame(frame)
    }

    /// Injects a custom channel event in headless tests without a WebSocket.
    pub fn inject_custom_event(
        &self,
        topic: impl Into<String>,
        event: impl Into<String>,
        payload: Value,
    ) {
        self.hub.inject_frame(PhoenixFrame::push(
            None,
            None,
            topic,
            PhoenixEvent::from(event.into()),
            payload,
        ));
    }
}
