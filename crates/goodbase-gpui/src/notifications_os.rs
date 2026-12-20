//! Native OS notification banners, multi-account unread badge aggregation, and click routing.

use std::collections::{BTreeMap, HashSet};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};

use goodbase_client::{Me, Notification, NotificationSubject};
use serde::{Deserialize, Serialize};
use url::Url;

use crate::realtime::NotificationPushEvent;
use crate::{DesktopApp, RegisteredScreen};

/// Platform notification permission state (requested only on explicit user opt-in).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
pub enum NotificationPermission {
    #[default]
    NotDetermined,
    Granted,
    Denied,
}

/// Account-scoped notification payload handed to an [`OsNotificationBridge`].
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct OsNotificationRequest {
    pub notification_id: String,
    pub account_slug: String,
    pub account_name: String,
    pub title: String,
    pub body: Option<String>,
    pub path: Option<String>,
}

impl OsNotificationRequest {
    /// Builds an [`OsNotificationRequest`] from an API [`Notification`] and its owning account.
    pub fn from_notification(
        notification: &Notification,
        account_slug: impl Into<String>,
        account_name: impl Into<String>,
    ) -> Self {
        let account_slug = account_slug.into();
        let account_name = account_name.into();
        let title = format_account_banner_title(&account_name, &account_slug, &notification.title);
        Self {
            notification_id: notification.id.clone(),
            account_slug,
            account_name,
            title,
            body: notification.body.clone(),
            path: notification.path.clone(),
        }
    }

    /// Formats the multi-account banner title as `"{account_name}: {title}"`.
    ///
    /// Idempotent when `self.title` already starts with the account prefix, and
    /// falls back to `self.account_slug` when `self.account_name` is blank.
    pub fn formatted_title(&self) -> String {
        format_account_banner_title(&self.account_name, &self.account_slug, &self.title)
    }
}

/// Formats a notification banner title prefixed with its owning account name.
pub fn format_account_banner_title(account_name: &str, account_slug: &str, title: &str) -> String {
    let label = if !account_name.trim().is_empty() {
        account_name.trim()
    } else {
        account_slug.trim()
    };
    if label.is_empty() {
        return title.to_string();
    }
    let prefix = format!("{label}: ");
    if title.starts_with(&prefix) {
        title.to_string()
    } else {
        format!("{prefix}{title}")
    }
}

/// Platform-agnostic bridge for OS notification permissions, native banners,
/// and dock/taskbar unread badge counts.
pub trait OsNotificationBridge: Send + Sync {
    /// Returns the current platform notification permission state without prompting.
    fn permission(&self) -> NotificationPermission;

    /// Requests platform notification permission.
    ///
    /// Must only be invoked on explicit user opt-in (for example from Settings
    /// or the Notifications inbox), never automatically on first launch.
    fn request_permission(&self) -> NotificationPermission;

    /// Delivers a native OS notification banner for `request`.
    fn send(&self, request: &OsNotificationRequest) -> Result<(), String>;

    /// Updates the dock/taskbar badge count across all accessible accounts.
    fn set_badge_count(&self, total_unread: usize);
}

impl<B: OsNotificationBridge + ?Sized> OsNotificationBridge for Arc<B> {
    fn permission(&self) -> NotificationPermission {
        (**self).permission()
    }

    fn request_permission(&self) -> NotificationPermission {
        (**self).request_permission()
    }

    fn send(&self, request: &OsNotificationRequest) -> Result<(), String> {
        (**self).send(request)
    }

    fn set_badge_count(&self, total_unread: usize) {
        (**self).set_badge_count(total_unread);
    }
}

impl<B: OsNotificationBridge + ?Sized> OsNotificationBridge for Box<B> {
    fn permission(&self) -> NotificationPermission {
        (**self).permission()
    }

    fn request_permission(&self) -> NotificationPermission {
        (**self).request_permission()
    }

    fn send(&self, request: &OsNotificationRequest) -> Result<(), String> {
        (**self).send(request)
    }

    fn set_badge_count(&self, total_unread: usize) {
        (**self).set_badge_count(total_unread);
    }
}

/// Production OS notification bridge backed by `notify-rust`.
///
/// Handles headless or missing D-Bus / OS notification environments cleanly by
/// returning `Err(String)` rather than panicking.
#[derive(Debug)]
pub struct DesktopOsNotificationBridge {
    app_name: String,
    permission: Mutex<NotificationPermission>,
    badge_count: AtomicUsize,
}

impl Default for DesktopOsNotificationBridge {
    fn default() -> Self {
        Self::new("Goodbase")
    }
}

impl DesktopOsNotificationBridge {
    /// Creates a new production bridge starting in [`NotificationPermission::NotDetermined`].
    pub fn new(app_name: impl Into<String>) -> Self {
        Self {
            app_name: app_name.into(),
            permission: Mutex::new(NotificationPermission::NotDetermined),
            badge_count: AtomicUsize::new(0),
        }
    }

    /// Returns the application name attached to outgoing OS notifications.
    pub fn app_name(&self) -> &str {
        &self.app_name
    }

    /// Returns the most recently synced dock/taskbar unread badge count.
    pub fn badge_count(&self) -> usize {
        self.badge_count.load(Ordering::Relaxed)
    }

    /// Constructs the [`notify_rust::Notification`] payload with an account-prefixed summary.
    pub fn build_notification(&self, request: &OsNotificationRequest) -> notify_rust::Notification {
        let mut notification = notify_rust::Notification::new();
        notification
            .appname(&self.app_name)
            .summary(&request.formatted_title());
        if let Some(body) = request.body.as_deref()
            && !body.is_empty()
        {
            notification.body(body);
        }
        notification
    }
}

impl OsNotificationBridge for DesktopOsNotificationBridge {
    fn permission(&self) -> NotificationPermission {
        *self
            .permission
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
    }

    fn request_permission(&self) -> NotificationPermission {
        let mut guard = self
            .permission
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        if *guard == NotificationPermission::NotDetermined {
            *guard = NotificationPermission::Granted;
        }
        *guard
    }

    fn send(&self, request: &OsNotificationRequest) -> Result<(), String> {
        let notification = self.build_notification(request);
        match std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            notification.show().map(drop)
        })) {
            Ok(Ok(())) => Ok(()),
            Ok(Err(err)) => Err(format!("failed to deliver OS notification: {err}")),
            Err(_) => Err("OS notification backend unavailable in current environment".to_string()),
        }
    }

    fn set_badge_count(&self, total_unread: usize) {
        self.badge_count.store(total_unread, Ordering::Relaxed);
    }
}

#[derive(Debug)]
struct MockBridgeState {
    permission: NotificationPermission,
    request_permission_result: NotificationPermission,
    permission_requested_count: usize,
    sent: Vec<OsNotificationRequest>,
    badge_counts: Vec<usize>,
    send_error: Option<String>,
}

/// Deterministic test double for [`OsNotificationBridge`].
#[derive(Debug)]
pub struct MockOsNotificationBridge {
    state: Mutex<MockBridgeState>,
}

impl Default for MockOsNotificationBridge {
    fn default() -> Self {
        Self::new()
    }
}

impl MockOsNotificationBridge {
    /// Creates a mock bridge starting at [`NotificationPermission::NotDetermined`]
    /// that grants permission when explicitly requested.
    pub fn new() -> Self {
        Self::with_permission(NotificationPermission::NotDetermined)
    }

    /// Creates a mock bridge initialized with `permission`.
    pub fn with_permission(permission: NotificationPermission) -> Self {
        Self {
            state: Mutex::new(MockBridgeState {
                permission,
                request_permission_result: NotificationPermission::Granted,
                permission_requested_count: 0,
                sent: Vec::new(),
                badge_counts: Vec::new(),
                send_error: None,
            }),
        }
    }

    /// Directly overrides the current permission state without incrementing `permission_requested_count`.
    pub fn set_permission(&self, permission: NotificationPermission) {
        let mut state = self
            .state
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        state.permission = permission;
    }

    /// Configures what [`OsNotificationBridge::request_permission`] returns when called from `NotDetermined`.
    pub fn set_request_permission_result(&self, result: NotificationPermission) {
        let mut state = self
            .state
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        state.request_permission_result = result;
    }

    /// Configures a deterministic error returned by [`OsNotificationBridge::send`].
    pub fn set_send_error(&self, error: Option<String>) {
        let mut state = self
            .state
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        state.send_error = error;
    }

    /// Returns how many times [`OsNotificationBridge::request_permission`] was called.
    pub fn permission_requested_count(&self) -> usize {
        self.state
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .permission_requested_count
    }

    /// Returns every [`OsNotificationRequest`] successfully delivered through [`OsNotificationBridge::send`].
    pub fn sent_notifications(&self) -> Vec<OsNotificationRequest> {
        self.state
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .sent
            .clone()
    }

    /// Returns the ordered history of dock/taskbar badge counts pushed via [`OsNotificationBridge::set_badge_count`].
    pub fn badge_counts(&self) -> Vec<usize> {
        self.state
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .badge_counts
            .clone()
    }

    /// Returns the latest badge count pushed to the bridge, if any.
    pub fn last_badge_count(&self) -> Option<usize> {
        self.state
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .badge_counts
            .last()
            .copied()
    }
}

impl OsNotificationBridge for MockOsNotificationBridge {
    fn permission(&self) -> NotificationPermission {
        self.state
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .permission
    }

    fn request_permission(&self) -> NotificationPermission {
        let mut state = self
            .state
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        state.permission_requested_count += 1;
        let next = match state.permission {
            NotificationPermission::NotDetermined => state.request_permission_result,
            existing => existing,
        };
        state.permission = next;
        next
    }

    fn send(&self, request: &OsNotificationRequest) -> Result<(), String> {
        let mut state = self
            .state
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        if let Some(err) = &state.send_error {
            return Err(err.clone());
        }
        state.sent.push(request.clone());
        Ok(())
    }

    fn set_badge_count(&self, total_unread: usize) {
        let mut state = self
            .state
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        state.badge_counts.push(total_unread);
    }
}

/// Local per-device preferences for native OS notification banners.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct DesktopNotificationPrefs {
    pub enabled: bool,
    pub mute_when_focused: bool,
}

impl Default for DesktopNotificationPrefs {
    fn default() -> Self {
        Self {
            enabled: false,
            mute_when_focused: true,
        }
    }
}

/// Result of evaluating an incoming notification for native OS banner delivery.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum DeliveryOutcome {
    /// OS notification banner was delivered.
    Delivered,
    /// Suppressed because local desktop notifications are disabled.
    SuppressedDisabled,
    /// Suppressed because OS notification permission is not granted.
    SuppressedPermission,
    /// Suppressed because `mute_when_focused` is enabled and the notification's
    /// account window is currently focused.
    SuppressedFocused,
    /// The OS bridge failed to display the notification banner.
    Failed(String),
}

/// Multi-account coordinator for aggregated dock/taskbar unread badges and
/// opt-in native OS notification banners.
#[derive(Debug)]
pub struct NotificationCenter<B: OsNotificationBridge> {
    bridge: B,
    prefs: DesktopNotificationPrefs,
    unread_by_account: BTreeMap<String, usize>,
}

impl<B: OsNotificationBridge + Default> Default for NotificationCenter<B> {
    fn default() -> Self {
        Self::new(B::default())
    }
}

impl<B: OsNotificationBridge> NotificationCenter<B> {
    /// Creates a coordinator with default device preferences (`enabled: false`, `mute_when_focused: true`).
    pub fn new(bridge: B) -> Self {
        Self::with_prefs(bridge, DesktopNotificationPrefs::default())
    }

    /// Creates a coordinator initialized with explicit local device preferences.
    pub fn with_prefs(bridge: B, prefs: DesktopNotificationPrefs) -> Self {
        Self {
            bridge,
            prefs,
            unread_by_account: BTreeMap::new(),
        }
    }

    /// Returns a reference to the underlying [`OsNotificationBridge`].
    pub fn bridge(&self) -> &B {
        &self.bridge
    }

    /// Returns the current local desktop notification preferences.
    pub fn prefs(&self) -> DesktopNotificationPrefs {
        self.prefs
    }

    /// Replaces the local desktop notification preferences without prompting for OS permission.
    pub fn set_prefs(&mut self, prefs: DesktopNotificationPrefs) {
        self.prefs = prefs;
    }

    /// Updates whether banners for the currently focused account window are muted.
    pub fn set_mute_when_focused(&mut self, mute: bool) {
        self.prefs.mute_when_focused = mute;
    }

    /// Disables local desktop notification banners without revoking OS permission.
    pub fn disable_desktop_alerts(&mut self) {
        self.prefs.enabled = false;
    }

    /// Explicitly opts in to desktop notification alerts by requesting OS permission.
    ///
    /// Enables `prefs.enabled` only when the OS grants permission.
    pub fn opt_in_desktop_alerts(&mut self) -> NotificationPermission {
        let permission = self.bridge.request_permission();
        self.prefs.enabled = permission == NotificationPermission::Granted;
        permission
    }

    /// Returns the tracked unread count for a single account slug.
    pub fn unread_count(&self, account_slug: &str) -> usize {
        self.unread_by_account
            .get(account_slug)
            .copied()
            .unwrap_or(0)
    }

    /// Returns the per-account unread count map across all tracked accessible accounts.
    pub fn unread_by_account(&self) -> &BTreeMap<String, usize> {
        &self.unread_by_account
    }

    /// Computes the aggregated unread count across all accessible accounts.
    pub fn total_unread(&self) -> usize {
        self.unread_by_account
            .values()
            .copied()
            .fold(0usize, usize::saturating_add)
    }

    /// Updates per-account unread counts from a realtime [`NotificationPushEvent`]
    /// and syncs the aggregated dock/taskbar badge count to the OS bridge.
    pub fn handle_push_event(&mut self, event: &NotificationPushEvent) -> usize {
        let (account_slug, unread_count) = match event {
            NotificationPushEvent::Joined {
                account_slug,
                unread_count,
            }
            | NotificationPushEvent::NewNotification {
                account_slug,
                unread_count,
                ..
            }
            | NotificationPushEvent::MarkedRead {
                account_slug,
                unread_count,
            } => (account_slug, *unread_count),
        };
        let count = usize::try_from(unread_count).unwrap_or(usize::MAX);
        self.set_account_unread(account_slug.clone(), count)
    }

    /// Sets the unread count for `account_slug` and syncs the aggregated dock/taskbar badge count.
    pub fn set_account_unread(
        &mut self,
        account_slug: impl Into<String>,
        unread_count: usize,
    ) -> usize {
        self.unread_by_account
            .insert(account_slug.into(), unread_count);
        let total = self.total_unread();
        self.bridge.set_badge_count(total);
        total
    }

    /// Removes `account_slug` from unread tracking (for example when access is revoked)
    /// and syncs the updated aggregated badge count.
    pub fn remove_account(&mut self, account_slug: &str) -> usize {
        let removed = self.unread_by_account.remove(account_slug).is_some();
        let total = self.total_unread();
        if removed {
            self.bridge.set_badge_count(total);
        }
        total
    }

    /// Clears all tracked accounts (for example on sign-out) and resets the dock/taskbar badge to `0`.
    pub fn clear_accounts(&mut self) {
        self.unread_by_account.clear();
        self.bridge.set_badge_count(0);
    }

    /// Evaluates an incoming [`Notification`] for OS banner delivery without ever
    /// requesting OS permission automatically.
    pub fn handle_incoming_notification(
        &self,
        notification: &Notification,
        account_slug: &str,
        account_name: &str,
        focused_account_slug: Option<&str>,
    ) -> DeliveryOutcome {
        if !self.prefs.enabled {
            return DeliveryOutcome::SuppressedDisabled;
        }
        if self.bridge.permission() != NotificationPermission::Granted {
            return DeliveryOutcome::SuppressedPermission;
        }
        if self.prefs.mute_when_focused && focused_account_slug == Some(account_slug) {
            return DeliveryOutcome::SuppressedFocused;
        }

        let request =
            OsNotificationRequest::from_notification(notification, account_slug, account_name);
        match self.bridge.send(&request) {
            Ok(()) => DeliveryOutcome::Delivered,
            Err(err) => DeliveryOutcome::Failed(err),
        }
    }
}

/// Account permission and OAuth scope snapshot used when gating notification click targets.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct AccountAccess {
    permissions: HashSet<String>,
    scopes: HashSet<String>,
}

impl AccountAccess {
    /// Creates an access set from account permissions and OAuth scopes.
    pub fn new(
        permissions: impl IntoIterator<Item = impl Into<String>>,
        scopes: impl IntoIterator<Item = impl Into<String>>,
    ) -> Self {
        Self {
            permissions: permissions.into_iter().map(Into::into).collect(),
            scopes: scopes.into_iter().map(Into::into).collect(),
        }
    }

    /// Creates an access set from a [`Me`] API payload.
    pub fn from_me(me: &Me) -> Self {
        Self::new(
            me.permissions.iter().cloned(),
            me.credential.scopes.iter().cloned(),
        )
    }

    /// Returns whether this account holds `permission`.
    pub fn can(&self, permission: &str) -> bool {
        self.permissions.contains(permission)
    }

    /// Returns whether this session holds OAuth `scope`.
    pub fn has_scope(&self, scope: &str) -> bool {
        self.scopes.contains(scope)
    }

    /// Returns whether `screen`'s declared permission and scope requirements are satisfied.
    pub fn allows_screen(&self, screen: &RegisteredScreen) -> bool {
        let perm_ok = screen
            .permission
            .as_deref()
            .is_none_or(|perm| self.can(perm));
        let scope_ok = screen
            .scope
            .as_deref()
            .is_none_or(|scope| self.has_scope(scope));
        perm_ok && scope_ok
    }
}

impl From<&Me> for AccountAccess {
    fn from(me: &Me) -> Self {
        Self::from_me(me)
    }
}

/// Optional product-registered hook mapping a [`NotificationSubject`] to a
/// registered `(route_key, route_params)` pair before URL/inbox fallback.
pub type SubjectResolver<'a> =
    dyn Fn(&NotificationSubject) -> Option<(&'static str, serde_json::Value)> + 'a;

/// Resolved navigation destination when clicking an OS notification or inbox item.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum NotificationClickTarget {
    /// Focus or open the account window and navigate to a permitted registered route as a kept tab.
    OpenKeptRoute {
        account_slug: String,
        route_key: &'static str,
        params: serde_json::Value,
    },
    /// Open a valid external or web-only HTTP(S) page in the system browser.
    OpenInBrowser { url: String },
    /// Focus or open the account window on its Notifications inbox.
    OpenInbox { account_slug: String },
}

/// Resolves the navigation target for clicking `notification` in `account_slug`.
///
/// Resolution priority:
/// 1. Account-relative `notification.path` matching a registered [`DesktopApp`] screen
///    via [`RegisteredScreen::path_matcher`] AND permitted by `access` -> [`NotificationClickTarget::OpenKeptRoute`].
/// 2. Optional `subject_resolver` mapping `notification.subject` to a registered
///    [`DesktopApp`] screen permitted by `access` -> [`NotificationClickTarget::OpenKeptRoute`].
/// 3. Valid `http://` or `https://` `notification.path` -> [`NotificationClickTarget::OpenInBrowser`].
/// 4. Fallback -> [`NotificationClickTarget::OpenInbox`].
pub fn resolve_notification_click(
    app: &DesktopApp,
    account_slug: &str,
    access: &AccountAccess,
    notification: &Notification,
    subject_resolver: Option<&SubjectResolver<'_>>,
) -> NotificationClickTarget {
    if let Some(raw_path) = notification.path.as_deref()
        && let Some((route_key, params)) =
            match_permitted_screen_path(app, account_slug, access, raw_path)
    {
        return NotificationClickTarget::OpenKeptRoute {
            account_slug: account_slug.to_string(),
            route_key,
            params,
        };
    }

    if let (Some(resolver), Some(subject)) = (subject_resolver, notification.subject.as_ref())
        && let Some((route_key, params)) = resolver(subject)
        && let Some(screen) = app.screens().get(route_key)
        && access.allows_screen(screen)
    {
        return NotificationClickTarget::OpenKeptRoute {
            account_slug: account_slug.to_string(),
            route_key: screen.key,
            params,
        };
    }

    if let Some(raw_path) = notification.path.as_deref()
        && let Some(url) = parse_external_http_url(raw_path)
    {
        return NotificationClickTarget::OpenInBrowser { url };
    }

    NotificationClickTarget::OpenInbox {
        account_slug: account_slug.to_string(),
    }
}

fn match_permitted_screen_path(
    app: &DesktopApp,
    account_slug: &str,
    access: &AccountAccess,
    raw_path: &str,
) -> Option<(&'static str, serde_json::Value)> {
    let candidates = extract_account_relative_candidates(raw_path, account_slug);
    for candidate in &candidates {
        for screen in app.screens().values() {
            if !access.allows_screen(screen) {
                continue;
            }
            if let Some(params) = (screen.path_matcher)(candidate) {
                return Some((screen.key, params));
            }
        }
    }
    None
}

fn extract_account_relative_candidates(raw_path: &str, account_slug: &str) -> Vec<String> {
    let trimmed = raw_path.trim();
    if !trimmed.starts_with('/') || trimmed.starts_with("//") {
        return Vec::new();
    }

    let stripped = match strip_account_prefix(trimmed, account_slug) {
        AccountPrefixMatch::Matched(rest) => rest,
        AccountPrefixMatch::DifferentAccount => return Vec::new(),
        AccountPrefixMatch::NotPrefixed => trimmed,
    };

    let normalized = if stripped.is_empty() {
        "/".to_string()
    } else if stripped.starts_with('/') {
        stripped.to_string()
    } else {
        format!("/{stripped}")
    };

    let raw_path_only = normalized.split(['?', '#']).next().unwrap_or(&normalized);
    let path_only = if raw_path_only.len() > 1 {
        raw_path_only.trim_end_matches('/')
    } else if raw_path_only.is_empty() {
        "/"
    } else {
        raw_path_only
    };

    let mut candidates = vec![path_only.to_string()];
    if normalized != path_only {
        candidates.push(normalized);
    }
    candidates
}

enum AccountPrefixMatch<'a> {
    Matched(&'a str),
    DifferentAccount,
    NotPrefixed,
}

fn strip_account_prefix<'a>(path: &'a str, account_slug: &str) -> AccountPrefixMatch<'a> {
    if account_slug.is_empty() {
        return AccountPrefixMatch::NotPrefixed;
    }
    for base in ["/dashboard/accounts/", "/accounts/"] {
        if let Some(after_base) = path.strip_prefix(base) {
            let slug = after_base.split(['/', '?', '#']).next().unwrap_or("");
            if slug == account_slug {
                let rest = &after_base[slug.len()..];
                return if rest.is_empty() {
                    AccountPrefixMatch::Matched("/")
                } else {
                    AccountPrefixMatch::Matched(rest)
                };
            }
            if !slug.is_empty() {
                return AccountPrefixMatch::DifferentAccount;
            }
        }
    }
    AccountPrefixMatch::NotPrefixed
}

fn parse_external_http_url(raw: &str) -> Option<String> {
    let trimmed = raw.trim();
    let parsed = Url::parse(trimmed).ok()?;
    match parsed.scheme() {
        "http" | "https" if parsed.has_host() => Some(parsed.to_string()),
        _ => None,
    }
}
