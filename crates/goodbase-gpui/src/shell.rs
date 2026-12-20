//! Account-scoped data context, one-window-per-account registry, and
//! layout-agnostic shell navigation context.

use std::collections::{BTreeMap, HashMap, HashSet, VecDeque};
use std::fmt;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, RwLock};

use goodbase_client::{Account, AccountClient, User};

use crate::Route;
use crate::queries::QueryClient;
use crate::realtime::AccountRealtime;
use crate::storage::{AccountPreferences, LastActiveSession};

/// Maximum number of recent [`ShellAction`] entries retained by [`ShellContext`].
pub const MAX_RECORDED_ACTIONS: usize = 256;

type AccessChangeCallback = Arc<dyn Fn(&AccountAccessSnapshot) + Send + Sync>;
type ShellDispatcher = Arc<dyn Fn(&ShellAction) + Send + Sync>;
type WindowCleanup = Box<dyn FnOnce() + Send>;

/// Immutable snapshot of an account window's current role, permissions, and OAuth scopes.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AccountAccessSnapshot {
    pub is_owner: bool,
    pub permissions: HashSet<String>,
    pub scopes: HashSet<String>,
    pub version: u64,
}

impl AccountAccessSnapshot {
    pub fn new(
        is_owner: bool,
        permissions: impl IntoIterator<Item = String>,
        scopes: impl IntoIterator<Item = String>,
    ) -> Self {
        Self {
            is_owner,
            permissions: permissions.into_iter().collect(),
            scopes: scopes.into_iter().collect(),
            version: 0,
        }
    }
}

/// Configuration bundle used to construct an [`AccountContext`].
pub struct AccountContextConfig {
    pub user: User,
    pub account: Account,
    pub access: AccountAccessSnapshot,
    pub client: AccountClient,
    pub queries: QueryClient,
    pub realtime: AccountRealtime,
    pub preferences: AccountPreferences,
}

/// Cheap, cloneable handle to identity, reactive permissions/scopes, SDK, queries,
/// realtime, and local preferences permanently bound to one account window.
#[derive(Clone)]
pub struct AccountContext {
    user: Arc<User>,
    account: Arc<Account>,
    access: Arc<RwLock<AccountAccessSnapshot>>,
    access_listeners: Arc<Mutex<BTreeMap<u64, AccessChangeCallback>>>,
    next_listener_id: Arc<AtomicU64>,
    client: AccountClient,
    queries: QueryClient,
    realtime: AccountRealtime,
    preferences: AccountPreferences,
}

impl AccountContext {
    pub fn from_config(config: AccountContextConfig) -> Self {
        Self {
            user: Arc::new(config.user),
            account: Arc::new(config.account),
            access: Arc::new(RwLock::new(config.access)),
            access_listeners: Arc::new(Mutex::new(BTreeMap::new())),
            next_listener_id: Arc::new(AtomicU64::new(1)),
            client: config.client,
            queries: config.queries,
            realtime: config.realtime,
            preferences: config.preferences,
        }
    }

    pub fn new(
        user: User,
        account: Account,
        access: AccountAccessSnapshot,
        client: AccountClient,
        queries: QueryClient,
        realtime: AccountRealtime,
        preferences: AccountPreferences,
    ) -> Self {
        Self::from_config(AccountContextConfig {
            user,
            account,
            access,
            client,
            queries,
            realtime,
            preferences,
        })
    }

    pub fn user(&self) -> &Arc<User> {
        &self.user
    }

    pub fn account(&self) -> &Arc<Account> {
        &self.account
    }

    pub fn is_owner(&self) -> bool {
        self.access
            .read()
            .unwrap_or_else(|e| e.into_inner())
            .is_owner
    }

    pub fn can(&self, permission: &str) -> bool {
        self.access
            .read()
            .unwrap_or_else(|e| e.into_inner())
            .permissions
            .contains(permission)
    }

    pub fn has_scope(&self, scope: &str) -> bool {
        self.access
            .read()
            .unwrap_or_else(|e| e.into_inner())
            .scopes
            .contains(scope)
    }

    /// Returns `true` when the account satisfies both optional permission and scope guards.
    pub fn is_screen_permitted(&self, permission: Option<&str>, scope: Option<&str>) -> bool {
        let access = self.access.read().unwrap_or_else(|e| e.into_inner());
        permission.is_none_or(|p| access.permissions.contains(p))
            && scope.is_none_or(|s| access.scopes.contains(s))
    }

    /// Returns an immutable snapshot of this account's current role, permissions, and scopes.
    pub fn access_snapshot(&self) -> AccountAccessSnapshot {
        self.access
            .read()
            .unwrap_or_else(|e| e.into_inner())
            .clone()
    }

    /// Monotonically increasing version counter bumped on every [`AccountContext::update_access`].
    pub fn access_version(&self) -> u64 {
        self.access
            .read()
            .unwrap_or_else(|e| e.into_inner())
            .version
    }

    /// Atomically updates role, permissions, and OAuth scopes across all clones of
    /// this [`AccountContext`] and notifies registered access listeners.
    pub fn update_access(
        &self,
        is_owner: bool,
        permissions: impl IntoIterator<Item = String>,
        scopes: impl IntoIterator<Item = String>,
    ) -> u64 {
        let snapshot = {
            let mut guard = self.access.write().unwrap_or_else(|e| e.into_inner());
            guard.is_owner = is_owner;
            guard.permissions = permissions.into_iter().collect();
            guard.scopes = scopes.into_iter().collect();
            guard.version += 1;
            guard.clone()
        };

        let callbacks: Vec<AccessChangeCallback> = self
            .access_listeners
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .values()
            .cloned()
            .collect();
        for callback in callbacks {
            callback(&snapshot);
        }

        snapshot.version
    }

    /// Returns a handle with updated immutable `user` and `account` identity snapshots
    /// sharing the same reactive access state, client, queries, realtime, and preferences.
    pub fn with_identity(&self, user: User, account: Account) -> Self {
        Self {
            user: Arc::new(user),
            account: Arc::new(account),
            access: Arc::clone(&self.access),
            access_listeners: Arc::clone(&self.access_listeners),
            next_listener_id: Arc::clone(&self.next_listener_id),
            client: self.client.clone(),
            queries: self.queries.clone(),
            realtime: self.realtime.clone(),
            preferences: self.preferences.clone(),
        }
    }

    /// Subscribes to reactive permission/scope changes on this account context.
    pub fn subscribe_access<F>(&self, callback: F) -> u64
    where
        F: Fn(&AccountAccessSnapshot) + Send + Sync + 'static,
    {
        let id = self.next_listener_id.fetch_add(1, Ordering::Relaxed);
        self.access_listeners
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .insert(id, Arc::new(callback));
        id
    }

    /// Removes a previously registered access-change listener.
    pub fn unsubscribe_access(&self, subscription_id: u64) -> bool {
        self.access_listeners
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .remove(&subscription_id)
            .is_some()
    }

    pub fn client(&self) -> &AccountClient {
        &self.client
    }

    pub fn queries(&self) -> &QueryClient {
        &self.queries
    }

    pub fn realtime(&self) -> &AccountRealtime {
        &self.realtime
    }

    pub fn preferences(&self) -> &AccountPreferences {
        &self.preferences
    }
}

/// Unique identifier for an open account window tracked by [`AccountWindowRegistry`].
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub struct AccountWindowId(pub u64);

impl fmt::Display for AccountWindowId {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "account-window-{}", self.0)
    }
}

/// Outcome of [`AccountWindowRegistry::open_or_focus`].
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum WindowActivation {
    /// No window was open for the account slug, so a new one was registered.
    Opened(AccountWindowId),
    /// A window was already open for the account slug and has been focused.
    Focused(AccountWindowId),
}

impl WindowActivation {
    pub fn window_id(self) -> AccountWindowId {
        match self {
            Self::Opened(id) | Self::Focused(id) => id,
        }
    }

    pub fn is_opened(self) -> bool {
        matches!(self, Self::Opened(_))
    }

    pub fn is_focused(self) -> bool {
        matches!(self, Self::Focused(_))
    }
}

struct AccountWindowEntry {
    window_id: AccountWindowId,
    cleanups: Vec<WindowCleanup>,
}

struct RegistryState {
    next_window_id: u64,
    by_slug: HashMap<String, AccountWindowEntry>,
    by_id: HashMap<AccountWindowId, String>,
    focus_order: Vec<String>,
}

impl Default for RegistryState {
    fn default() -> Self {
        Self {
            next_window_id: 1,
            by_slug: HashMap::new(),
            by_id: HashMap::new(),
            focus_order: Vec::new(),
        }
    }
}

/// Enforces strictly one open window per Goodbase account slug, tracks the last
/// active account slug, and releases account-scoped resources on window close or sign-out.
#[derive(Clone, Default)]
pub struct AccountWindowRegistry {
    state: Arc<Mutex<RegistryState>>,
}

impl fmt::Debug for AccountWindowRegistry {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let state = self.state.lock().unwrap_or_else(|e| e.into_inner());
        f.debug_struct("AccountWindowRegistry")
            .field("open_accounts", &state.focus_order)
            .field("last_active_slug", &state.focus_order.last())
            .finish()
    }
}

impl AccountWindowRegistry {
    pub fn new() -> Self {
        Self::default()
    }

    /// Opens a window for `slug` or focuses the already-open window for that account.
    pub fn open_or_focus(&self, slug: impl Into<String>) -> WindowActivation {
        self.open_or_focus_inner(slug.into(), None)
    }

    /// Opens a window for `slug` with a cleanup callback invoked when the window closes,
    /// or focuses the already-open window (dropping `on_close` without invoking it).
    pub fn open_or_focus_with_cleanup<F>(
        &self,
        slug: impl Into<String>,
        on_close: F,
    ) -> WindowActivation
    where
        F: FnOnce() + Send + 'static,
    {
        self.open_or_focus_inner(slug.into(), Some(Box::new(on_close)))
    }

    fn open_or_focus_inner(
        &self,
        slug: String,
        on_close: Option<WindowCleanup>,
    ) -> WindowActivation {
        let mut state = self.state.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(existing) = state.by_slug.get(&slug) {
            let id = existing.window_id;
            touch_focus_order(&mut state.focus_order, &slug);
            return WindowActivation::Focused(id);
        }

        let id = AccountWindowId(state.next_window_id);
        state.next_window_id += 1;

        let mut cleanups = Vec::new();
        if let Some(cleanup) = on_close {
            cleanups.push(cleanup);
        }

        state.by_slug.insert(
            slug.clone(),
            AccountWindowEntry {
                window_id: id,
                cleanups,
            },
        );
        state.by_id.insert(id, slug.clone());
        touch_focus_order(&mut state.focus_order, &slug);
        WindowActivation::Opened(id)
    }

    /// Attaches a resource-release hook to an already-open account window.
    pub fn register_cleanup<F>(&self, slug: &str, on_close: F) -> bool
    where
        F: FnOnce() + Send + 'static,
    {
        let mut state = self.state.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(entry) = state.by_slug.get_mut(slug) {
            entry.cleanups.push(Box::new(on_close));
            true
        } else {
            false
        }
    }

    /// Marks an open account window as the most recently focused window.
    pub fn mark_focused(&self, slug: &str) -> Option<AccountWindowId> {
        let mut state = self.state.lock().unwrap_or_else(|e| e.into_inner());
        let id = state.by_slug.get(slug)?.window_id;
        touch_focus_order(&mut state.focus_order, slug);
        Some(id)
    }

    pub fn window_id_for(&self, slug: &str) -> Option<AccountWindowId> {
        let state = self.state.lock().unwrap_or_else(|e| e.into_inner());
        state.by_slug.get(slug).map(|entry| entry.window_id)
    }

    pub fn slug_for_window(&self, window_id: AccountWindowId) -> Option<String> {
        let state = self.state.lock().unwrap_or_else(|e| e.into_inner());
        state.by_id.get(&window_id).cloned()
    }

    pub fn is_open(&self, slug: &str) -> bool {
        let state = self.state.lock().unwrap_or_else(|e| e.into_inner());
        state.by_slug.contains_key(slug)
    }

    pub fn open_count(&self) -> usize {
        let state = self.state.lock().unwrap_or_else(|e| e.into_inner());
        state.by_slug.len()
    }

    /// Returns currently open account slugs ordered from least to most recently focused.
    pub fn open_accounts(&self) -> Vec<String> {
        let state = self.state.lock().unwrap_or_else(|e| e.into_inner());
        state.focus_order.clone()
    }

    /// Returns the most recently active open account slug, if any window is open.
    pub fn last_active_slug(&self) -> Option<String> {
        let state = self.state.lock().unwrap_or_else(|e| e.into_inner());
        state.focus_order.last().cloned()
    }

    /// Builds a [`LastActiveSession`] payload from the current active account window.
    pub fn last_active_session(
        &self,
        server_origin: impl Into<String>,
        user_id: impl Into<String>,
    ) -> Option<LastActiveSession> {
        self.last_active_slug()
            .map(|account_slug| LastActiveSession {
                server_origin: server_origin.into(),
                user_id: user_id.into(),
                account_slug,
            })
    }

    /// Closes the window bound to `slug` and runs its registered resource-release hooks.
    pub fn close(&self, slug: &str) -> Option<AccountWindowId> {
        let (window_id, cleanups) = {
            let mut state = self.state.lock().unwrap_or_else(|e| e.into_inner());
            let entry = state.by_slug.remove(slug)?;
            state.by_id.remove(&entry.window_id);
            state.focus_order.retain(|item| item != slug);
            (entry.window_id, entry.cleanups)
        };

        for cleanup in cleanups {
            cleanup();
        }
        Some(window_id)
    }

    /// Closes an open account window by its [`AccountWindowId`] and returns its slug.
    pub fn close_by_id(&self, window_id: AccountWindowId) -> Option<String> {
        let (slug, cleanups) = {
            let mut state = self.state.lock().unwrap_or_else(|e| e.into_inner());
            let slug = state.by_id.remove(&window_id)?;
            let cleanups = state
                .by_slug
                .remove(&slug)
                .map(|entry| entry.cleanups)
                .unwrap_or_default();
            state.focus_order.retain(|item| *item != slug);
            (slug, cleanups)
        };

        for cleanup in cleanups {
            cleanup();
        }
        Some(slug)
    }

    /// Closes every open account window (used on sign-out), releasing all account
    /// resources and clearing the last active account slug.
    pub fn close_all(&self) -> Vec<String> {
        let (closed_slugs, cleanups) = {
            let mut state = self.state.lock().unwrap_or_else(|e| e.into_inner());
            let closed_slugs = std::mem::take(&mut state.focus_order);
            state.by_id.clear();
            let mut cleanups = Vec::new();
            for (_, mut entry) in state.by_slug.drain() {
                cleanups.append(&mut entry.cleanups);
            }
            (closed_slugs, cleanups)
        };

        for cleanup in cleanups {
            cleanup();
        }
        closed_slugs
    }
}

fn touch_focus_order(order: &mut Vec<String>, slug: &str) {
    order.retain(|existing| existing != slug);
    order.push(slug.to_string());
}

/// Recorded navigation or chrome action dispatched through [`ShellContext`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ShellAction {
    Open {
        key: &'static str,
        params: serde_json::Value,
        kept: bool,
    },
    KeepOpen,
    Back,
    Close,
    SetTitle(String),
    OpenCommandPalette,
    OpenAccount(String),
}

/// Layout-agnostic presentation and navigation handle for an open account window.
///
/// Dialogs, alert dialogs, sheets, and toast notifications are intentionally
/// left to `gpui_kit::component::WindowExt` directly on `&mut Window`.
#[derive(Clone, Default)]
pub struct ShellContext {
    actions: Arc<Mutex<VecDeque<ShellAction>>>,
    dispatcher: Arc<RwLock<Option<ShellDispatcher>>>,
}

impl ShellContext {
    pub fn new() -> Self {
        Self::default()
    }

    /// Creates a [`ShellContext`] wired to a live dispatcher callback.
    pub fn with_dispatcher<F>(dispatcher: F) -> Self
    where
        F: Fn(&ShellAction) + Send + Sync + 'static,
    {
        let shell = Self::new();
        shell.set_dispatcher(dispatcher);
        shell
    }

    /// Attaches or replaces the live callback receiving every dispatched [`ShellAction`].
    pub fn set_dispatcher<F>(&self, dispatcher: F)
    where
        F: Fn(&ShellAction) + Send + Sync + 'static,
    {
        let mut guard = self.dispatcher.write().unwrap_or_else(|e| e.into_inner());
        *guard = Some(Arc::new(dispatcher));
    }

    /// Detaches the live dispatcher callback (for example, when closing a window).
    pub fn clear_dispatcher(&self) {
        let mut guard = self.dispatcher.write().unwrap_or_else(|e| e.into_inner());
        *guard = None;
    }

    pub fn open<R: Route>(&self, route: R) {
        if let Ok(params) = serde_json::to_value(route) {
            self.push(ShellAction::Open {
                key: R::KEY,
                params,
                kept: false,
            });
        }
    }

    pub fn open_kept<R: Route>(&self, route: R) {
        if let Ok(params) = serde_json::to_value(route) {
            self.push(ShellAction::Open {
                key: R::KEY,
                params,
                kept: true,
            });
        }
    }

    /// Dispatches an already-erased route key and JSON parameters through the shell.
    pub fn open_raw(&self, key: &'static str, params: serde_json::Value, kept: bool) {
        self.push(ShellAction::Open { key, params, kept });
    }

    pub fn keep_open(&self) {
        self.push(ShellAction::KeepOpen);
    }

    pub fn back(&self) {
        self.push(ShellAction::Back);
    }

    pub fn close(&self) {
        self.push(ShellAction::Close);
    }

    pub fn set_title(&self, title: impl Into<String>) {
        self.push(ShellAction::SetTitle(title.into()));
    }

    pub fn open_command_palette(&self) {
        self.push(ShellAction::OpenCommandPalette);
    }

    pub fn open_account(&self, slug: impl Into<String>) {
        self.push(ShellAction::OpenAccount(slug.into()));
    }

    /// Returns recorded shell actions (used by headless tests and live inspection).
    pub fn recorded_actions(&self) -> Vec<ShellAction> {
        self.actions
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .iter()
            .cloned()
            .collect()
    }

    /// Clears previously recorded shell actions without detaching the live dispatcher.
    pub fn clear_recorded_actions(&self) {
        self.actions
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clear();
    }

    fn push(&self, action: ShellAction) {
        {
            let mut actions = self.actions.lock().unwrap_or_else(|e| e.into_inner());
            if actions.len() >= MAX_RECORDED_ACTIONS {
                actions.pop_front();
            }
            actions.push_back(action.clone());
        }

        let dispatcher = self
            .dispatcher
            .read()
            .unwrap_or_else(|e| e.into_inner())
            .clone();
        if let Some(dispatch) = dispatcher {
            dispatch(&action);
        }
    }
}
