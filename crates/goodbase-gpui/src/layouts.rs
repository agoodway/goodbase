//! Standard single-page layout, Workspace tabbed split-pane layout, and the
//! compact GPUI [`ShellView`] chrome.

use std::collections::{BTreeMap, HashMap, HashSet};
use std::fmt;
use std::hash::{Hash, Hasher};
use std::rc::Rc;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};

use gpui_kit::component::{Icon, IconName};
use gpui_kit::{
    AnyElement, AnyView, App, AppContext as _, ClickEvent, Context, Div, Entity, FocusHandle,
    Focusable, FontWeight, Hsla, InteractiveElement as _, IntoElement, KeyDownEvent,
    ParentElement as _, Render, StatefulInteractiveElement as _, Styled as _, Subscription, Task,
    Window, div, px,
};

use crate::palette::{CommandPaletteEvent, CommandPaletteView, PaletteActivation, PaletteItemKind};
use crate::realtime::RealtimeStatus;
use crate::shell::{AccountContext, AccountWindowRegistry, ShellAction, ShellContext};
use crate::storage::{SavedTab, WORKSPACE_SNAPSHOT_VERSION, WorkspaceSnapshot};
use crate::ui::{
    CompactMetrics, FONT_MONO, FONT_SANS, GoodbaseColors, StatusLampState, account_tile,
    brand_mark, empty_state, error_panel, status_lamp,
};
use crate::{DesktopApp, Layout, LayoutPolicy, Route};

/// Distinguishes a reusable preview tab from a durable kept tab in Workspace mode.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TabKind {
    Preview,
    Kept,
}

/// Canonical, type-erased route identity used for navigation history, tab
/// deduplication, and Workspace snapshot persistence.
#[derive(Debug, Clone)]
pub struct RouteIdentity {
    pub key: &'static str,
    pub params: serde_json::Value,
}

impl RouteIdentity {
    pub fn new(key: &'static str, params: serde_json::Value) -> Self {
        Self { key, params }
    }

    /// Creates a parameterless route identity matching unit `Route` structs
    /// (which serialize to `serde_json::Value::Null`).
    pub fn unit(key: &'static str) -> Self {
        Self {
            key,
            params: serde_json::Value::Null,
        }
    }

    pub fn from_route<R: Route>(route: &R) -> Result<Self, serde_json::Error> {
        Ok(Self {
            key: R::KEY,
            params: serde_json::to_value(route)?,
        })
    }

    pub fn to_saved_tab(&self) -> SavedTab {
        SavedTab {
            route_key: self.key.to_string(),
            params: self.params.clone(),
        }
    }
}

impl PartialEq for RouteIdentity {
    fn eq(&self, other: &Self) -> bool {
        self.key == other.key && self.params == other.params
    }
}

impl Eq for RouteIdentity {}

impl Hash for RouteIdentity {
    fn hash<H: Hasher>(&self, state: &mut H) {
        self.key.hash(state);
        hash_canonical_json(&self.params, state);
    }
}

fn hash_canonical_json<H: Hasher>(value: &serde_json::Value, state: &mut H) {
    match value {
        serde_json::Value::Null => 0u8.hash(state),
        serde_json::Value::Bool(flag) => {
            1u8.hash(state);
            flag.hash(state);
        }
        serde_json::Value::Number(num) => {
            2u8.hash(state);
            num.hash(state);
        }
        serde_json::Value::String(text) => {
            3u8.hash(state);
            text.hash(state);
        }
        serde_json::Value::Array(items) => {
            4u8.hash(state);
            items.len().hash(state);
            for item in items {
                hash_canonical_json(item, state);
            }
        }
        serde_json::Value::Object(map) => {
            5u8.hash(state);
            map.len().hash(state);
            let mut entries: Vec<(&str, &serde_json::Value)> =
                map.iter().map(|(k, v)| (k.as_str(), v)).collect();
            entries.sort_unstable_by_key(|(k, _)| *k);
            for (k, v) in entries {
                k.hash(state);
                hash_canonical_json(v, state);
            }
        }
    }
}

/// Active route entry in [`StandardLayoutState`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct StandardEntry {
    pub route: RouteIdentity,
    pub title: String,
}

/// Single-page layout state with back navigation history.
#[derive(Debug, Clone, Default)]
pub struct StandardLayoutState {
    current: Option<StandardEntry>,
    history: Vec<StandardEntry>,
}

impl StandardLayoutState {
    pub fn new(initial: Option<StandardEntry>) -> Self {
        Self {
            current: initial,
            history: Vec::new(),
        }
    }

    /// Initializes Standard layout at `app.home_key()` when registered and permitted.
    pub fn with_home(app: &DesktopApp, account: &AccountContext) -> Self {
        let catalog = AppLayoutCatalog::from_app(app);
        Self::with_catalog_home(&catalog, account)
    }

    fn with_catalog_home(catalog: &AppLayoutCatalog, account: &AccountContext) -> Self {
        let initial = catalog.permitted_home(account).map(|meta| StandardEntry {
            route: RouteIdentity::unit(meta.key),
            title: meta.title.clone(),
        });
        Self::new(initial)
    }

    pub fn current(&self) -> Option<&StandardEntry> {
        self.current.as_ref()
    }

    pub fn current_route(&self) -> Option<&RouteIdentity> {
        self.current.as_ref().map(|entry| &entry.route)
    }

    pub fn history(&self) -> &[StandardEntry] {
        &self.history
    }

    pub fn can_go_back(&self) -> bool {
        !self.history.is_empty()
    }

    /// Navigates to `route`, pushing the previous route onto the back history stack.
    ///
    /// Re-opening the exact current [`RouteIdentity`] updates its title without
    /// pushing a duplicate history frame.
    pub fn open(&mut self, route: RouteIdentity, title: impl Into<String>) {
        let title = title.into();
        if let Some(current) = self.current.as_mut()
            && current.route == route
        {
            current.title = title;
            return;
        }
        if let Some(previous) = self.current.take() {
            self.history.push(previous);
        }
        self.current = Some(StandardEntry { route, title });
    }

    /// Pops the most recent route from history and makes it current.
    pub fn back(&mut self) -> Option<&StandardEntry> {
        let previous = self.history.pop()?;
        self.current = Some(previous);
        self.current.as_ref()
    }

    /// Closes the current route, restoring the previous history entry if present.
    pub fn close(&mut self) -> Option<StandardEntry> {
        let closed = self.current.take()?;
        self.current = self.history.pop();
        Some(closed)
    }

    /// Updates the title of the current route, returning `false` if none is open.
    pub fn set_title(&mut self, title: impl Into<String>) -> bool {
        if let Some(current) = self.current.as_mut() {
            current.title = title.into();
            true
        } else {
            false
        }
    }
}

/// Unique identifier for a split pane in [`WorkspaceLayoutState`].
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub struct PaneId(pub u64);

impl fmt::Display for PaneId {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "pane-{}", self.0)
    }
}

/// Unique identifier for an open tab in [`WorkspaceLayoutState`].
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub struct TabId(pub u64);

impl fmt::Display for TabId {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "tab-{}", self.0)
    }
}

/// One open tab inside a Workspace pane.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TabEntry {
    pub id: TabId,
    pub route: RouteIdentity,
    pub title: String,
    pub kind: TabKind,
}

/// One pane in a Workspace split layout holding ordered tabs and an active selection.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PaneState {
    pub id: PaneId,
    pub tabs: Vec<TabEntry>,
    pub active_tab: Option<TabId>,
}

impl PaneState {
    pub fn active_tab(&self) -> Option<&TabEntry> {
        let active = self.active_tab?;
        self.tabs.iter().find(|tab| tab.id == active)
    }

    pub fn preview_tab(&self) -> Option<&TabEntry> {
        self.tabs.iter().find(|tab| tab.kind == TabKind::Preview)
    }

    pub fn kept_tabs(&self) -> impl Iterator<Item = &TabEntry> {
        self.tabs.iter().filter(|tab| tab.kind == TabKind::Kept)
    }
}

/// Tabbed split-pane Workspace layout engine enforcing the single reusable
/// preview tab rule, kept tab promotion, route deduplication, and filtered
/// snapshot persistence.
#[derive(Debug, Clone)]
pub struct WorkspaceLayoutState {
    panes: Vec<PaneState>,
    active_pane: PaneId,
    next_pane_id: u64,
    next_tab_id: u64,
}

impl Default for WorkspaceLayoutState {
    fn default() -> Self {
        Self::new()
    }
}

impl WorkspaceLayoutState {
    pub fn new() -> Self {
        let root_pane = PaneId(1);
        Self {
            panes: vec![PaneState {
                id: root_pane,
                tabs: Vec::new(),
                active_tab: None,
            }],
            active_pane: root_pane,
            next_pane_id: 2,
            next_tab_id: 1,
        }
    }

    /// Initializes Workspace layout with `app.home_key()` opened as a kept tab
    /// when registered and permitted.
    pub fn with_home(app: &DesktopApp, account: &AccountContext) -> Self {
        let catalog = AppLayoutCatalog::from_app(app);
        Self::with_catalog_home(&catalog, account)
    }

    fn with_catalog_home(catalog: &AppLayoutCatalog, account: &AccountContext) -> Self {
        let mut state = Self::new();
        if let Some(meta) = catalog.permitted_home(account) {
            state.open_kept(RouteIdentity::unit(meta.key), meta.title.clone());
        }
        state
    }

    pub fn active_pane_id(&self) -> PaneId {
        self.active_pane
    }

    pub fn active_pane(&self) -> &PaneState {
        let idx = self.active_pane_index();
        &self.panes[idx]
    }

    pub fn panes(&self) -> &[PaneState] {
        &self.panes
    }

    pub fn active_tab(&self) -> Option<&TabEntry> {
        self.active_pane().active_tab()
    }

    pub fn active_route(&self) -> Option<&RouteIdentity> {
        self.active_tab().map(|tab| &tab.route)
    }

    /// Returns the active pane's current reusable preview tab, if one exists.
    pub fn preview_tab(&self) -> Option<&TabEntry> {
        self.active_pane().preview_tab()
    }

    /// Returns all [`TabKind::Kept`] tabs across all panes in pane/tab order.
    pub fn kept_tabs(&self) -> Vec<&TabEntry> {
        self.panes
            .iter()
            .flat_map(|pane| pane.kept_tabs())
            .collect()
    }

    /// Returns all open tabs across all panes in pane/tab order.
    pub fn all_tabs(&self) -> Vec<&TabEntry> {
        self.panes
            .iter()
            .flat_map(|pane| pane.tabs.iter())
            .collect()
    }

    /// Single reusable preview tab rule:
    /// - Focuses an existing matching tab (preview or kept) if already open.
    /// - Otherwise replaces the active pane's current [`TabKind::Preview`] tab
    ///   in place, or creates one if none exists.
    pub fn open(&mut self, route: RouteIdentity, title: impl Into<String>) -> TabId {
        if let Some((pane_idx, tab_idx)) = self.find_route_location(&route) {
            let pane = &mut self.panes[pane_idx];
            let tab_id = pane.tabs[tab_idx].id;
            pane.active_tab = Some(tab_id);
            self.active_pane = pane.id;
            return tab_id;
        }

        let id = self.allocate_tab_id();
        let pane_idx = self.active_pane_index();
        let pane = &mut self.panes[pane_idx];
        let entry = TabEntry {
            id,
            route,
            title: title.into(),
            kind: TabKind::Preview,
        };

        if let Some(preview_idx) = pane.tabs.iter().position(|t| t.kind == TabKind::Preview) {
            pane.tabs[preview_idx] = entry;
        } else {
            pane.tabs.push(entry);
        }
        pane.active_tab = Some(id);
        id
    }

    /// Kept tab rule:
    /// - Focuses an existing matching tab (promoting `Preview -> Kept` if needed).
    /// - Otherwise opens a new [`TabKind::Kept`] tab without displacing other tabs.
    pub fn open_kept(&mut self, route: RouteIdentity, title: impl Into<String>) -> TabId {
        if let Some((pane_idx, tab_idx)) = self.find_route_location(&route) {
            let pane = &mut self.panes[pane_idx];
            let tab = &mut pane.tabs[tab_idx];
            tab.kind = TabKind::Kept;
            let tab_id = tab.id;
            pane.active_tab = Some(tab_id);
            self.active_pane = pane.id;
            return tab_id;
        }

        let id = self.allocate_tab_id();
        let pane_idx = self.active_pane_index();
        let pane = &mut self.panes[pane_idx];
        pane.tabs.push(TabEntry {
            id,
            route,
            title: title.into(),
            kind: TabKind::Kept,
        });
        pane.active_tab = Some(id);
        id
    }

    /// Promotes the active tab from [`TabKind::Preview`] to [`TabKind::Kept`].
    /// Returns `false` if there is no active tab or it is already kept.
    pub fn keep_open(&mut self) -> bool {
        let pane_idx = self.active_pane_index();
        let pane = &mut self.panes[pane_idx];
        let Some(active_id) = pane.active_tab else {
            return false;
        };
        if let Some(tab) = pane.tabs.iter_mut().find(|tab| tab.id == active_id)
            && tab.kind == TabKind::Preview
        {
            tab.kind = TabKind::Kept;
            return true;
        }
        false
    }

    /// Focuses an open tab by ID, switching the active pane if it lives in another pane.
    pub fn focus_tab(&mut self, tab_id: TabId) -> bool {
        for pane in &mut self.panes {
            if pane.tabs.iter().any(|tab| tab.id == tab_id) {
                pane.active_tab = Some(tab_id);
                self.active_pane = pane.id;
                return true;
            }
        }
        false
    }

    /// Focuses an existing pane by ID.
    pub fn focus_pane(&mut self, pane_id: PaneId) -> bool {
        if self.panes.iter().any(|pane| pane.id == pane_id) {
            self.active_pane = pane_id;
            true
        } else {
            false
        }
    }

    /// Closes a specific tab by ID and selects a neighbor tab if it was active.
    pub fn close_tab(&mut self, tab_id: TabId) -> Option<TabEntry> {
        for pane in &mut self.panes {
            if let Some(idx) = pane.tabs.iter().position(|tab| tab.id == tab_id) {
                let removed = pane.tabs.remove(idx);
                if pane.active_tab == Some(tab_id) {
                    pane.active_tab = if pane.tabs.is_empty() {
                        None
                    } else {
                        let next_idx = idx.min(pane.tabs.len() - 1);
                        Some(pane.tabs[next_idx].id)
                    };
                }
                return Some(removed);
            }
        }
        None
    }

    /// Closes the currently active tab in the active pane.
    pub fn close_active_tab(&mut self) -> Option<TabEntry> {
        let active_id = self.active_pane().active_tab?;
        self.close_tab(active_id)
    }

    /// Updates the title of the active tab in the active pane.
    pub fn set_title(&mut self, title: impl Into<String>) -> bool {
        let pane_idx = self.active_pane_index();
        let pane = &mut self.panes[pane_idx];
        let Some(active_id) = pane.active_tab else {
            return false;
        };
        if let Some(tab) = pane.tabs.iter_mut().find(|tab| tab.id == active_id) {
            tab.title = title.into();
            true
        } else {
            false
        }
    }

    /// Splits a new empty pane beside existing panes and focuses it.
    pub fn split_pane(&mut self) -> PaneId {
        let id = PaneId(self.next_pane_id);
        self.next_pane_id += 1;
        self.panes.push(PaneState {
            id,
            tabs: Vec::new(),
            active_tab: None,
        });
        self.active_pane = id;
        id
    }

    /// Splits a new pane and opens `route` inside it (or focuses an existing
    /// duplicate tab if that route is already open elsewhere).
    pub fn split_pane_with(
        &mut self,
        route: RouteIdentity,
        title: impl Into<String>,
        kind: TabKind,
    ) -> (PaneId, TabId) {
        let pane_id = self.split_pane();
        let tab_id = match kind {
            TabKind::Preview => self.open(route, title),
            TabKind::Kept => self.open_kept(route, title),
        };
        (pane_id, tab_id)
    }

    /// Closes `pane_id` unless it is the last remaining pane.
    pub fn close_pane(&mut self, pane_id: PaneId) -> bool {
        if self.panes.len() <= 1 {
            return false;
        }
        let Some(idx) = self.panes.iter().position(|pane| pane.id == pane_id) else {
            return false;
        };
        self.panes.remove(idx);
        if self.active_pane == pane_id {
            let fallback_idx = idx.saturating_sub(1).min(self.panes.len() - 1);
            self.active_pane = self.panes[fallback_idx].id;
        }
        true
    }

    /// Serializes ONLY [`TabKind::Kept`] tabs; temporary preview tabs stay closed.
    pub fn to_snapshot(&self) -> WorkspaceSnapshot {
        let kept_tabs = self
            .kept_tabs()
            .into_iter()
            .map(|tab| tab.route.to_saved_tab())
            .collect();
        WorkspaceSnapshot::new(kept_tabs)
    }

    /// Restores kept tabs that are still registered in `app` AND permitted by
    /// `account` (`permission` + `scope`), falling back cleanly to `app.home_key()`
    /// if no saved tabs survive.
    pub fn from_snapshot(
        snapshot: &WorkspaceSnapshot,
        app: &DesktopApp,
        account: &AccountContext,
    ) -> Self {
        let catalog = AppLayoutCatalog::from_app(app);
        Self::from_snapshot_with_catalog(snapshot, &catalog, account)
    }

    fn from_snapshot_with_catalog(
        snapshot: &WorkspaceSnapshot,
        catalog: &AppLayoutCatalog,
        account: &AccountContext,
    ) -> Self {
        let mut state = Self::new();

        let version_compatible =
            snapshot.version == 0 || snapshot.version == WORKSPACE_SNAPSHOT_VERSION;
        if version_compatible {
            for saved in &snapshot.kept_tabs {
                let Some(meta) = catalog.screens.get(saved.route_key.as_str()) else {
                    continue;
                };
                if !account.is_screen_permitted(meta.permission.as_deref(), meta.scope.as_deref()) {
                    continue;
                }
                state.open_kept(
                    RouteIdentity::new(meta.key, saved.params.clone()),
                    meta.title.clone(),
                );
            }
        }

        if state.kept_tabs().is_empty()
            && let Some(meta) = catalog.permitted_home(account)
        {
            state.open_kept(RouteIdentity::unit(meta.key), meta.title.clone());
        }

        state
    }

    fn active_pane_index(&self) -> usize {
        self.panes
            .iter()
            .position(|pane| pane.id == self.active_pane)
            .unwrap_or(0)
    }

    fn allocate_tab_id(&mut self) -> TabId {
        let id = TabId(self.next_tab_id);
        self.next_tab_id += 1;
        id
    }

    fn find_route_location(&self, route: &RouteIdentity) -> Option<(usize, usize)> {
        let active_idx = self.active_pane_index();
        if let Some(tab_idx) = self.panes[active_idx]
            .tabs
            .iter()
            .position(|tab| tab.route == *route)
        {
            return Some((active_idx, tab_idx));
        }

        for (pane_idx, pane) in self.panes.iter().enumerate() {
            if pane_idx == active_idx {
                continue;
            }
            if let Some(tab_idx) = pane.tabs.iter().position(|tab| tab.route == *route) {
                return Some((pane_idx, tab_idx));
            }
        }
        None
    }
}

/// Permission-filtered, section/order-sorted sidebar entry rendered by [`ShellView`].
#[derive(Clone)]
pub struct SidebarItem {
    pub key: &'static str,
    pub label: String,
    pub icon: IconName,
    pub section: String,
    pub order: i32,
}

/// Returns visible sidebar items for `account`, filtered by `account.can(...)`
/// and `account.has_scope(...)` and sorted by `(section, order, label, key)`.
pub fn visible_sidebar_items(app: &DesktopApp, account: &AccountContext) -> Vec<SidebarItem> {
    let mut items: Vec<SidebarItem> = app
        .screens()
        .values()
        .filter_map(|screen| {
            let entry = screen.sidebar.as_ref()?;
            if !account.is_screen_permitted(screen.permission.as_deref(), screen.scope.as_deref()) {
                return None;
            }
            Some(SidebarItem {
                key: screen.key,
                label: entry.label.clone(),
                icon: entry.icon.clone(),
                section: entry.section.clone(),
                order: entry.order,
            })
        })
        .collect();

    items.sort_by(|a, b| {
        a.section
            .cmp(&b.section)
            .then_with(|| a.order.cmp(&b.order))
            .then_with(|| a.label.cmp(&b.label))
            .then_with(|| a.key.cmp(b.key))
    });
    items
}

/// Resolves the effective [`Layout`] under a product's [`LayoutPolicy`].
pub fn resolve_layout(policy: LayoutPolicy, requested: Option<Layout>) -> Layout {
    match policy {
        LayoutPolicy::StandardOnly => Layout::Standard,
        LayoutPolicy::WorkspaceOnly => Layout::Workspace,
        LayoutPolicy::UserSelectable { default } => requested.unwrap_or(default),
    }
}

#[derive(Debug, Clone)]
struct ScreenMeta {
    key: &'static str,
    title: String,
    permission: Option<String>,
    scope: Option<String>,
}

/// Thread-safe projection of [`DesktopApp`] screen metadata and layout policy
/// used by live [`ShellContext`] dispatchers without capturing non-`Send` view factories.
#[derive(Debug, Clone)]
struct AppLayoutCatalog {
    layout_policy: LayoutPolicy,
    home_key: Option<&'static str>,
    screens: BTreeMap<&'static str, ScreenMeta>,
}

impl AppLayoutCatalog {
    fn from_app(app: &DesktopApp) -> Self {
        let screens = app
            .screens()
            .values()
            .map(|screen| {
                (
                    screen.key,
                    ScreenMeta {
                        key: screen.key,
                        title: screen.title.clone(),
                        permission: screen.permission.clone(),
                        scope: screen.scope.clone(),
                    },
                )
            })
            .collect();
        Self {
            layout_policy: app.layout_policy(),
            home_key: app.home_key(),
            screens,
        }
    }

    fn permitted_home(&self, account: &AccountContext) -> Option<&ScreenMeta> {
        let key = self.home_key?;
        let meta = self.screens.get(key)?;
        if account.is_screen_permitted(meta.permission.as_deref(), meta.scope.as_deref()) {
            Some(meta)
        } else {
            None
        }
    }
}

/// Active shell layout state machine inside one account window.
#[derive(Debug, Clone)]
pub enum ActiveLayout {
    Standard(StandardLayoutState),
    Workspace(WorkspaceLayoutState),
}

impl ActiveLayout {
    pub fn kind(&self) -> Layout {
        match self {
            Self::Standard(_) => Layout::Standard,
            Self::Workspace(_) => Layout::Workspace,
        }
    }
}

type ShellChangeCallback = Arc<dyn Fn() + Send + Sync>;

struct ShellState {
    layout: ActiveLayout,
    command_palette_open: bool,
    version: u64,
}

/// Shared, thread-safe live shell controller backing an open account window.
///
/// Connects [`ShellContext`] action dispatches directly to the window's active
/// [`StandardLayoutState`] or [`WorkspaceLayoutState`] and optional
/// [`AccountWindowRegistry`].
#[derive(Clone)]
pub struct ShellStateHandle {
    catalog: Arc<AppLayoutCatalog>,
    account: AccountContext,
    registry: Option<AccountWindowRegistry>,
    inner: Arc<Mutex<ShellState>>,
    change_listeners: Arc<Mutex<BTreeMap<u64, ShellChangeCallback>>>,
    next_listener_id: Arc<AtomicU64>,
}

impl ShellStateHandle {
    pub fn new(
        app: &DesktopApp,
        account: AccountContext,
        requested_layout: Option<Layout>,
        snapshot: Option<&WorkspaceSnapshot>,
        registry: Option<AccountWindowRegistry>,
    ) -> Self {
        let catalog = Arc::new(AppLayoutCatalog::from_app(app));
        let effective_layout = resolve_layout(catalog.layout_policy, requested_layout);
        let active = match effective_layout {
            Layout::Standard => {
                ActiveLayout::Standard(StandardLayoutState::with_catalog_home(&catalog, &account))
            }
            Layout::Workspace => {
                let workspace = match snapshot {
                    Some(saved) => {
                        WorkspaceLayoutState::from_snapshot_with_catalog(saved, &catalog, &account)
                    }
                    None => WorkspaceLayoutState::with_catalog_home(&catalog, &account),
                };
                ActiveLayout::Workspace(workspace)
            }
        };

        Self {
            catalog,
            account,
            registry,
            inner: Arc::new(Mutex::new(ShellState {
                layout: active,
                command_palette_open: false,
                version: 0,
            })),
            change_listeners: Arc::new(Mutex::new(BTreeMap::new())),
            next_listener_id: Arc::new(AtomicU64::new(1)),
        }
    }

    /// Registers a listener invoked after any state mutation on this handle.
    pub fn subscribe_changes(&self, cb: impl Fn() + Send + Sync + 'static) -> u64 {
        let id = self.next_listener_id.fetch_add(1, Ordering::Relaxed);
        self.change_listeners
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .insert(id, Arc::new(cb));
        id
    }

    /// Removes a previously registered change listener.
    pub fn unsubscribe_changes(&self, id: u64) -> bool {
        self.change_listeners
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .remove(&id)
            .is_some()
    }

    fn notify_changes(&self) {
        let callbacks: Vec<ShellChangeCallback> = self
            .change_listeners
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .values()
            .cloned()
            .collect();
        for callback in callbacks {
            callback();
        }
    }

    /// Connects `shell` so every [`ShellAction`] updates this window's live state.
    pub fn bind_shell(&self, shell: &ShellContext) {
        let handle = self.clone();
        shell.set_dispatcher(move |action| {
            handle.apply_action(action);
        });
    }

    /// Applies one [`ShellAction`] to the active layout or window registry.
    pub fn apply_action(&self, action: &ShellAction) {
        let changed = match action {
            ShellAction::Open { key, params, kept } => {
                let Some(meta) = self.catalog.screens.get(key) else {
                    return;
                };
                if !self
                    .account
                    .is_screen_permitted(meta.permission.as_deref(), meta.scope.as_deref())
                {
                    return;
                }
                let route = RouteIdentity::new(meta.key, params.clone());
                let title = meta.title.clone();
                let mut state = self.inner.lock().unwrap_or_else(|e| e.into_inner());
                match &mut state.layout {
                    ActiveLayout::Standard(standard) => standard.open(route, title),
                    ActiveLayout::Workspace(workspace) => {
                        if *kept {
                            workspace.open_kept(route, title);
                        } else {
                            workspace.open(route, title);
                        }
                    }
                }
                state.version += 1;
                true
            }
            ShellAction::KeepOpen => {
                let mut state = self.inner.lock().unwrap_or_else(|e| e.into_inner());
                if let ActiveLayout::Workspace(workspace) = &mut state.layout
                    && workspace.keep_open()
                {
                    state.version += 1;
                    true
                } else {
                    false
                }
            }
            ShellAction::Back => {
                let mut state = self.inner.lock().unwrap_or_else(|e| e.into_inner());
                if let ActiveLayout::Standard(standard) = &mut state.layout
                    && standard.back().is_some()
                {
                    state.version += 1;
                    true
                } else {
                    false
                }
            }
            ShellAction::Close => {
                let mut state = self.inner.lock().unwrap_or_else(|e| e.into_inner());
                let changed = match &mut state.layout {
                    ActiveLayout::Standard(standard) => standard.close().is_some(),
                    ActiveLayout::Workspace(workspace) => workspace.close_active_tab().is_some(),
                };
                if changed {
                    state.version += 1;
                }
                changed
            }
            ShellAction::SetTitle(title) => {
                let mut state = self.inner.lock().unwrap_or_else(|e| e.into_inner());
                let changed = match &mut state.layout {
                    ActiveLayout::Standard(standard) => standard.set_title(title.clone()),
                    ActiveLayout::Workspace(workspace) => workspace.set_title(title.clone()),
                };
                if changed {
                    state.version += 1;
                }
                changed
            }
            ShellAction::OpenCommandPalette => {
                let mut state = self.inner.lock().unwrap_or_else(|e| e.into_inner());
                state.command_palette_open = true;
                state.version += 1;
                true
            }
            ShellAction::OpenAccount(slug) => {
                if let Some(registry) = &self.registry {
                    registry.open_or_focus(slug.clone());
                }
                false
            }
        };

        if changed {
            self.notify_changes();
        }
    }

    pub fn layout_policy(&self) -> LayoutPolicy {
        self.catalog.layout_policy
    }

    pub fn layout(&self) -> Layout {
        self.inner
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .layout
            .kind()
    }

    /// Switches between [`Layout::Standard`] and [`Layout::Workspace`] when
    /// permitted by [`LayoutPolicy::UserSelectable`].
    pub fn set_layout(&self, target: Layout) -> bool {
        if !matches!(
            self.catalog.layout_policy,
            LayoutPolicy::UserSelectable { .. }
        ) {
            return false;
        }
        {
            let mut state = self.inner.lock().unwrap_or_else(|e| e.into_inner());
            if state.layout.kind() == target {
                return true;
            }
            let next = match (&state.layout, target) {
                (ActiveLayout::Standard(standard), Layout::Workspace) => {
                    let mut workspace = WorkspaceLayoutState::new();
                    if let Some(entry) = standard.current() {
                        workspace.open_kept(entry.route.clone(), entry.title.clone());
                    } else if let Some(meta) = self.catalog.permitted_home(&self.account) {
                        workspace.open_kept(RouteIdentity::unit(meta.key), meta.title.clone());
                    }
                    ActiveLayout::Workspace(workspace)
                }
                (ActiveLayout::Workspace(workspace), Layout::Standard) => {
                    let initial = workspace.active_tab().map(|tab| StandardEntry {
                        route: tab.route.clone(),
                        title: tab.title.clone(),
                    });
                    ActiveLayout::Standard(StandardLayoutState::new(initial))
                }
                _ => return true,
            };
            state.layout = next;
            state.version += 1;
        }
        self.notify_changes();
        true
    }

    pub fn active_route(&self) -> Option<RouteIdentity> {
        let state = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        match &state.layout {
            ActiveLayout::Standard(standard) => standard.current_route().cloned(),
            ActiveLayout::Workspace(workspace) => workspace.active_route().cloned(),
        }
    }

    pub fn active_title(&self) -> Option<String> {
        let state = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        match &state.layout {
            ActiveLayout::Standard(standard) => standard.current().map(|e| e.title.clone()),
            ActiveLayout::Workspace(workspace) => workspace.active_tab().map(|t| t.title.clone()),
        }
    }

    pub fn can_go_back(&self) -> bool {
        let state = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        match &state.layout {
            ActiveLayout::Standard(standard) => standard.can_go_back(),
            ActiveLayout::Workspace(_) => false,
        }
    }

    pub fn kept_tabs(&self) -> Vec<TabEntry> {
        let state = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        match &state.layout {
            ActiveLayout::Standard(_) => Vec::new(),
            ActiveLayout::Workspace(workspace) => {
                workspace.kept_tabs().into_iter().cloned().collect()
            }
        }
    }

    pub fn preview_tab(&self) -> Option<TabEntry> {
        let state = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        match &state.layout {
            ActiveLayout::Standard(_) => None,
            ActiveLayout::Workspace(workspace) => workspace.preview_tab().cloned(),
        }
    }

    pub fn panes(&self) -> Vec<PaneState> {
        let state = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        match &state.layout {
            ActiveLayout::Standard(_) => Vec::new(),
            ActiveLayout::Workspace(workspace) => workspace.panes().to_vec(),
        }
    }

    pub fn split_pane(&self) -> Option<PaneId> {
        let pane_id = {
            let mut state = self.inner.lock().unwrap_or_else(|e| e.into_inner());
            if let ActiveLayout::Workspace(workspace) = &mut state.layout {
                let id = workspace.split_pane();
                state.version += 1;
                Some(id)
            } else {
                None
            }
        };
        if pane_id.is_some() {
            self.notify_changes();
        }
        pane_id
    }

    pub fn close_pane(&self, pane_id: PaneId) -> bool {
        let closed = {
            let mut state = self.inner.lock().unwrap_or_else(|e| e.into_inner());
            if let ActiveLayout::Workspace(workspace) = &mut state.layout
                && workspace.close_pane(pane_id)
            {
                state.version += 1;
                true
            } else {
                false
            }
        };
        if closed {
            self.notify_changes();
        }
        closed
    }

    pub fn focus_tab(&self, tab_id: TabId) -> bool {
        let focused = {
            let mut state = self.inner.lock().unwrap_or_else(|e| e.into_inner());
            if let ActiveLayout::Workspace(workspace) = &mut state.layout
                && workspace.focus_tab(tab_id)
            {
                state.version += 1;
                true
            } else {
                false
            }
        };
        if focused {
            self.notify_changes();
        }
        focused
    }

    pub fn focus_pane(&self, pane_id: PaneId) -> bool {
        let focused = {
            let mut state = self.inner.lock().unwrap_or_else(|e| e.into_inner());
            if let ActiveLayout::Workspace(workspace) = &mut state.layout
                && workspace.focus_pane(pane_id)
            {
                state.version += 1;
                true
            } else {
                false
            }
        };
        if focused {
            self.notify_changes();
        }
        focused
    }

    pub fn close_tab(&self, tab_id: TabId) -> Option<TabEntry> {
        let removed = {
            let mut state = self.inner.lock().unwrap_or_else(|e| e.into_inner());
            if let ActiveLayout::Workspace(workspace) = &mut state.layout {
                let removed = workspace.close_tab(tab_id);
                if removed.is_some() {
                    state.version += 1;
                }
                removed
            } else {
                None
            }
        };
        if removed.is_some() {
            self.notify_changes();
        }
        removed
    }

    pub fn to_snapshot(&self) -> Option<WorkspaceSnapshot> {
        let state = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        match &state.layout {
            ActiveLayout::Standard(_) => None,
            ActiveLayout::Workspace(workspace) => Some(workspace.to_snapshot()),
        }
    }

    pub fn restore_snapshot(&self, snapshot: &WorkspaceSnapshot) -> bool {
        {
            let mut state = self.inner.lock().unwrap_or_else(|e| e.into_inner());
            if !matches!(state.layout, ActiveLayout::Workspace(_)) {
                return false;
            }
            state.layout =
                ActiveLayout::Workspace(WorkspaceLayoutState::from_snapshot_with_catalog(
                    snapshot,
                    &self.catalog,
                    &self.account,
                ));
            state.version += 1;
        }
        self.notify_changes();
        true
    }

    pub fn command_palette_open(&self) -> bool {
        self.inner
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .command_palette_open
    }

    pub fn set_command_palette_open(&self, open: bool) {
        {
            let mut state = self.inner.lock().unwrap_or_else(|e| e.into_inner());
            state.command_palette_open = open;
            state.version += 1;
        }
        self.notify_changes();
    }

    pub fn version(&self) -> u64 {
        self.inner.lock().unwrap_or_else(|e| e.into_inner()).version
    }

    fn snapshot_layout(&self) -> ActiveLayout {
        self.inner
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .layout
            .clone()
    }
}

/// Compact Goodbase desktop account window shell view hosting the sidebar,
/// top bar, Standard or Workspace layout body, active screen views, and status bar.
pub struct ShellView {
    app: Rc<DesktopApp>,
    account: AccountContext,
    shell: ShellContext,
    state: ShellStateHandle,
    focus_handle: FocusHandle,
    cached_views: HashMap<RouteIdentity, AnyView>,
    palette_view: Option<Entity<CommandPaletteView>>,
    _palette_subscription: Option<Subscription>,
    state_listener_id: u64,
    _state_sync_task: Task<()>,
}

impl Focusable for ShellView {
    fn focus_handle(&self, _cx: &App) -> FocusHandle {
        self.focus_handle.clone()
    }
}

impl Drop for ShellView {
    fn drop(&mut self) {
        self.state.unsubscribe_changes(self.state_listener_id);
    }
}

impl ShellView {
    pub fn new(
        app: Rc<DesktopApp>,
        account: AccountContext,
        shell: ShellContext,
        cx: &mut Context<Self>,
    ) -> Self {
        let state = ShellStateHandle::new(&app, account.clone(), None, None, None);
        state.bind_shell(&shell);
        Self::with_state(app, account, shell, state, cx)
    }

    pub fn with_state(
        app: Rc<DesktopApp>,
        account: AccountContext,
        shell: ShellContext,
        state: ShellStateHandle,
        cx: &mut Context<Self>,
    ) -> Self {
        let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel::<()>();
        let state_listener_id = state.subscribe_changes(move || {
            let _ = tx.send(());
        });
        let state_sync_task = cx.spawn(async move |this, cx| {
            while rx.recv().await.is_some() {
                while rx.try_recv().is_ok() {}
                if this.update(cx, |_, cx| cx.notify()).is_err() {
                    break;
                }
            }
        });

        Self {
            app,
            account,
            shell,
            state,
            focus_handle: cx.focus_handle(),
            cached_views: HashMap::new(),
            palette_view: None,
            _palette_subscription: None,
            state_listener_id,
            _state_sync_task: state_sync_task,
        }
    }

    pub fn state(&self) -> &ShellStateHandle {
        &self.state
    }

    pub fn account(&self) -> &AccountContext {
        &self.account
    }

    pub fn shell(&self) -> &ShellContext {
        &self.shell
    }

    pub fn palette_view(&self) -> Option<&Entity<CommandPaletteView>> {
        self.palette_view.as_ref()
    }

    pub fn visible_sidebar_items(&self) -> Vec<SidebarItem> {
        visible_sidebar_items(&self.app, &self.account)
    }

    /// Triggers a GPUI re-render after external state changes.
    pub fn refresh(&mut self, cx: &mut Context<Self>) {
        cx.notify();
    }

    fn ensure_palette_view(
        &mut self,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> Entity<CommandPaletteView> {
        if let Some(existing) = &self.palette_view {
            return existing.clone();
        }

        let app = Rc::clone(&self.app);
        let account = self.account.clone();
        let palette = cx.new(|cx| CommandPaletteView::for_app(&app, account, cx));
        let subscription = cx.subscribe_in(
            &palette,
            window,
            |this, _emitter, event: &CommandPaletteEvent, window, cx| match event {
                CommandPaletteEvent::Activated(activation) => {
                    this.handle_palette_activation(activation, window, cx);
                    window.focus(&this.focus_handle, cx);
                }
                CommandPaletteEvent::Dismissed => {
                    this.close_palette(cx);
                    window.focus(&this.focus_handle, cx);
                }
            },
        );
        let focus_handle = palette.read(cx).focus_handle(cx);
        window.focus(&focus_handle, cx);
        self.palette_view = Some(palette.clone());
        self._palette_subscription = Some(subscription);
        palette
    }

    fn clear_palette_view(&mut self) {
        self.palette_view = None;
        self._palette_subscription = None;
    }

    fn close_palette(&mut self, cx: &mut Context<Self>) {
        self.clear_palette_view();
        if self.state.command_palette_open() {
            self.state.set_command_palette_open(false);
        }
        cx.notify();
    }

    fn handle_palette_activation(
        &mut self,
        activation: &PaletteActivation,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        self.close_palette(cx);
        if let Some(ShellAction::Open { key, params, kept }) = activation.to_shell_action() {
            self.shell.open_raw(key, params, kept);
            return;
        }
        if let PaletteItemKind::ExecuteCommand { id } = &activation.item.kind {
            let handler = self.app.commands().iter().find_map(|cmd| {
                if cmd.id == *id
                    && self
                        .account
                        .is_screen_permitted(cmd.permission.as_deref(), cmd.scope.as_deref())
                {
                    Some(Arc::clone(&cmd.handler))
                } else {
                    None
                }
            });
            if let Some(handler) = handler {
                handler(self.account.clone(), self.shell.clone(), window, cx);
            }
        }
    }

    fn handle_key_down(
        &mut self,
        event: &KeyDownEvent,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let modifiers = event.keystroke.modifiers;
        let primary = if cfg!(target_os = "macos") {
            modifiers.platform && !modifiers.control
        } else {
            modifiers.control && !modifiers.platform
        };
        if !primary || modifiers.alt || modifiers.shift {
            return;
        }

        if event.keystroke.key.eq_ignore_ascii_case("k") {
            let next_open = !self.state.command_palette_open();
            self.state.set_command_palette_open(next_open);
            if next_open {
                let _ = self.ensure_palette_view(window, cx);
            } else {
                self.clear_palette_view();
                window.focus(&self.focus_handle, cx);
            }
            cx.notify();
        } else if event.keystroke.key == "," && self.app.has_screen("base.settings") {
            self.close_palette(cx);
            self.shell
                .open_raw("base.settings", serde_json::Value::Null, false);
            cx.notify();
        }
    }

    fn prune_cached_views(&mut self, layout: &ActiveLayout) {
        let mut live_routes: HashSet<RouteIdentity> = HashSet::new();
        match layout {
            ActiveLayout::Standard(standard) => {
                if let Some(entry) = standard.current() {
                    live_routes.insert(entry.route.clone());
                }
            }
            ActiveLayout::Workspace(workspace) => {
                for tab in workspace.all_tabs() {
                    live_routes.insert(tab.route.clone());
                }
            }
        }
        self.cached_views
            .retain(|route, _| live_routes.contains(route));
    }

    fn resolve_screen_element(
        &mut self,
        route: &RouteIdentity,
        title: &str,
        colors: &GoodbaseColors,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> AnyElement {
        let Some(screen) = self.app.screens().get(route.key) else {
            return empty_state(
                "Screen unavailable",
                &format!("Route `{}` is not registered in this app.", route.key),
                colors,
            )
            .into_any_element();
        };

        if !self
            .account
            .is_screen_permitted(screen.permission.as_deref(), screen.scope.as_deref())
        {
            return error_panel(
                "Access denied",
                &format!(
                    "This account does not have permission to open {}.",
                    screen.title
                ),
                colors,
            )
            .into_any_element();
        }

        if let Some(existing) = self.cached_views.get(route) {
            return div().size_full().child(existing.clone()).into_any_element();
        }

        if let Some(factory) = &screen.factory {
            match factory(
                route.params.clone(),
                self.account.clone(),
                self.shell.clone(),
                window,
                cx,
            ) {
                Ok(view) => {
                    self.cached_views.insert(route.clone(), view.clone());
                    return div().size_full().child(view).into_any_element();
                }
                Err(err) => {
                    return error_panel(
                        "Invalid route parameters",
                        &format!("Could not decode `{}`: {err}", route.key),
                        colors,
                    )
                    .into_any_element();
                }
            }
        }

        render_stub_placeholder(title, route.key, colors).into_any_element()
    }

    fn render_top_bar(
        &self,
        active_title: Option<&str>,
        active_layout: Layout,
        colors: &GoodbaseColors,
        cx: &mut Context<Self>,
    ) -> Div {
        let brand = self.app.brand_config();
        let account_slug = self.account.account().slug.clone();

        let mut left = div()
            .flex()
            .flex_row()
            .items_center()
            .gap(px(12.0))
            .min_w(px(0.0))
            .child(brand_mark(&brand.mark, &brand.name, colors))
            .child(
                div()
                    .font_family(FONT_MONO)
                    .text_size(CompactMetrics::MONO_METADATA)
                    .text_color(colors.text_muted)
                    .whitespace_nowrap()
                    .child(format!("/ {account_slug}")),
            );

        if let Some(title) = active_title {
            left = left.child(
                div()
                    .font_family(FONT_MONO)
                    .text_size(CompactMetrics::MONO_METADATA)
                    .font_weight(FontWeight::MEDIUM)
                    .text_color(colors.base_content)
                    .truncate()
                    .child(format!("/ {title}")),
            );
        }

        let mut right = div().flex().flex_row().items_center().gap(px(8.0));

        if matches!(
            self.app.layout_policy(),
            LayoutPolicy::UserSelectable { .. }
        ) {
            right = right.child(self.render_layout_switcher(active_layout, colors, cx));
        }

        let switcher_slug = account_slug.clone();
        right = right
            .child(
                div()
                    .id("shell-command-palette-trigger")
                    .flex()
                    .flex_row()
                    .items_center()
                    .gap(px(4.0))
                    .h(px(24.0))
                    .px(px(8.0))
                    .rounded(CompactMetrics::BUTTON_RADIUS)
                    .bg(colors.base_100)
                    .border(CompactMetrics::HAIRLINE_BORDER)
                    .border_color(colors.line)
                    .font_family(FONT_MONO)
                    .text_size(CompactMetrics::MONO_METADATA)
                    .text_color(colors.text_muted)
                    .cursor_pointer()
                    .on_click(cx.listener(|this, _event: &ClickEvent, _window, cx| {
                        this.shell.open_command_palette();
                        cx.notify();
                    }))
                    .child("$ Commands"),
            )
            .child(
                div()
                    .id("shell-account-switcher")
                    .flex()
                    .flex_row()
                    .items_center()
                    .h(px(24.0))
                    .px(px(8.0))
                    .rounded(CompactMetrics::BUTTON_RADIUS)
                    .bg(colors.base_100)
                    .border(CompactMetrics::HAIRLINE_BORDER)
                    .border_color(colors.line)
                    .font_family(FONT_MONO)
                    .text_size(CompactMetrics::MONO_METADATA)
                    .font_weight(FontWeight::MEDIUM)
                    .text_color(colors.base_content)
                    .cursor_pointer()
                    .on_click(cx.listener(move |this, _event: &ClickEvent, _window, cx| {
                        this.shell.open_account(switcher_slug.clone());
                        cx.notify();
                    }))
                    .child(format!("@{account_slug}")),
            );

        div()
            .flex()
            .flex_row()
            .items_center()
            .justify_between()
            .h(CompactMetrics::TOP_BAR_HEIGHT)
            .px(px(12.0))
            .bg(colors.base_200)
            .border_b(CompactMetrics::HAIRLINE_BORDER)
            .border_color(colors.line)
            .child(left)
            .child(right)
    }

    fn render_layout_switcher(
        &self,
        active_layout: Layout,
        colors: &GoodbaseColors,
        cx: &mut Context<Self>,
    ) -> Div {
        let standard_active = active_layout == Layout::Standard;
        let workspace_active = active_layout == Layout::Workspace;

        div()
            .flex()
            .flex_row()
            .items_center()
            .rounded(CompactMetrics::BUTTON_RADIUS)
            .border(CompactMetrics::HAIRLINE_BORDER)
            .border_color(colors.line)
            .bg(colors.base_100)
            .overflow_hidden()
            .child(
                div()
                    .id("shell-layout-standard")
                    .px(px(8.0))
                    .py(px(3.0))
                    .font_family(FONT_MONO)
                    .text_size(CompactMetrics::UPPERCASE_LABEL)
                    .font_weight(FontWeight::MEDIUM)
                    .cursor_pointer()
                    .bg(if standard_active {
                        colors.primary.opacity(0.15)
                    } else {
                        Hsla::transparent_black()
                    })
                    .text_color(if standard_active {
                        colors.primary
                    } else {
                        colors.text_muted
                    })
                    .on_click(cx.listener(|this, _event: &ClickEvent, _window, cx| {
                        if this.state.set_layout(Layout::Standard) {
                            cx.notify();
                        }
                    }))
                    .child("Standard"),
            )
            .child(
                div()
                    .id("shell-layout-workspace")
                    .px(px(8.0))
                    .py(px(3.0))
                    .font_family(FONT_MONO)
                    .text_size(CompactMetrics::UPPERCASE_LABEL)
                    .font_weight(FontWeight::MEDIUM)
                    .cursor_pointer()
                    .bg(if workspace_active {
                        colors.primary.opacity(0.15)
                    } else {
                        Hsla::transparent_black()
                    })
                    .text_color(if workspace_active {
                        colors.primary
                    } else {
                        colors.text_muted
                    })
                    .on_click(cx.listener(|this, _event: &ClickEvent, _window, cx| {
                        if this.state.set_layout(Layout::Workspace) {
                            cx.notify();
                        }
                    }))
                    .child("Workspace"),
            )
    }

    fn render_sidebar(
        &self,
        active_key: Option<&'static str>,
        colors: &GoodbaseColors,
        cx: &mut Context<Self>,
    ) -> Div {
        let items = self.visible_sidebar_items();
        let mut nav = div().flex().flex_col().flex_1().gap(px(2.0)).p(px(8.0));

        let mut current_section: Option<String> = None;
        for (idx, item) in items.into_iter().enumerate() {
            if current_section.as_deref() != Some(item.section.as_str()) {
                current_section = Some(item.section.clone());
                nav = nav.child(
                    div()
                        .px(px(8.0))
                        .pt(px(8.0))
                        .pb(px(4.0))
                        .font_family(FONT_MONO)
                        .text_size(CompactMetrics::UPPERCASE_LABEL)
                        .font_weight(FontWeight::SEMIBOLD)
                        .text_color(colors.text_muted)
                        .child(format!("// {}", item.section.to_uppercase())),
                );
            }

            let is_active = active_key == Some(item.key);
            let route_key = item.key;
            let row_bg = if is_active {
                colors.primary.opacity(0.12)
            } else {
                Hsla::transparent_black()
            };
            let row_fg = if is_active {
                colors.primary
            } else {
                colors.base_content
            };

            nav = nav.child(
                div()
                    .id(("shell-sidebar-item", idx))
                    .flex()
                    .flex_row()
                    .items_center()
                    .gap(px(8.0))
                    .min_h(CompactMetrics::ROW_HEIGHT)
                    .px(px(8.0))
                    .rounded(CompactMetrics::BADGE_RADIUS)
                    .bg(row_bg)
                    .text_color(row_fg)
                    .cursor_pointer()
                    .on_click(cx.listener(move |this, _event: &ClickEvent, _window, cx| {
                        this.shell
                            .open_raw(route_key, serde_json::Value::Null, false);
                        cx.notify();
                    }))
                    .child(
                        Icon::new(item.icon)
                            .w(px(14.0))
                            .h(px(14.0))
                            .text_color(row_fg),
                    )
                    .child(
                        div()
                            .font_family(FONT_SANS)
                            .text_size(CompactMetrics::BODY_TEXT)
                            .font_weight(if is_active {
                                FontWeight::SEMIBOLD
                            } else {
                                FontWeight::NORMAL
                            })
                            .truncate()
                            .child(item.label),
                    ),
            );
        }

        let account = self.account.account();
        let initials = account_initials(&account.name, &account.slug);
        let role = if self.account.is_owner() {
            "Owner"
        } else {
            "Member"
        };

        div()
            .flex()
            .flex_col()
            .flex_shrink_0()
            .w(CompactMetrics::SIDEBAR_WIDTH)
            .bg(colors.base_200)
            .border_r(CompactMetrics::HAIRLINE_BORDER)
            .border_color(colors.line)
            .child(nav)
            .child(
                div()
                    .p(px(8.0))
                    .border_t(CompactMetrics::HAIRLINE_BORDER)
                    .border_color(colors.line)
                    .child(account_tile(&initials, &account.name, role, colors)),
            )
    }

    fn render_standard_body(
        &mut self,
        standard: &StandardLayoutState,
        colors: &GoodbaseColors,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> Div {
        let mut container = div()
            .flex()
            .flex_col()
            .flex_1()
            .min_w(px(0.0))
            .min_h(px(0.0))
            .bg(colors.base_100);

        if standard.can_go_back() {
            container = container.child(
                div()
                    .flex()
                    .flex_row()
                    .items_center()
                    .gap(px(8.0))
                    .h(px(32.0))
                    .px(px(12.0))
                    .bg(colors.base_200)
                    .border_b(CompactMetrics::HAIRLINE_BORDER)
                    .border_color(colors.line)
                    .child(
                        div()
                            .id("shell-standard-back")
                            .px(px(6.0))
                            .py(px(2.0))
                            .rounded(CompactMetrics::BUTTON_RADIUS)
                            .border(CompactMetrics::HAIRLINE_BORDER)
                            .border_color(colors.line)
                            .bg(colors.base_100)
                            .font_family(FONT_MONO)
                            .text_size(CompactMetrics::MONO_METADATA)
                            .text_color(colors.base_content)
                            .cursor_pointer()
                            .on_click(cx.listener(|this, _event: &ClickEvent, _window, cx| {
                                this.shell.back();
                                cx.notify();
                            }))
                            .child("<- Back"),
                    ),
            );
        }

        let content = match standard.current() {
            Some(entry) => {
                self.resolve_screen_element(&entry.route, &entry.title, colors, window, cx)
            }
            None => empty_state(
                "No screen open",
                "Select a screen from the sidebar to continue.",
                colors,
            )
            .into_any_element(),
        };

        container.child(
            div()
                .flex()
                .flex_col()
                .flex_1()
                .min_w(px(0.0))
                .min_h(px(0.0))
                .p(px(16.0))
                .child(content),
        )
    }

    fn render_workspace_body(
        &mut self,
        workspace: &WorkspaceLayoutState,
        colors: &GoodbaseColors,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> Div {
        let mut row = div()
            .flex()
            .flex_row()
            .flex_1()
            .min_w(px(0.0))
            .min_h(px(0.0))
            .bg(colors.base_100);

        let pane_count = workspace.panes().len();
        let active_pane_id = workspace.active_pane_id();

        for (pane_idx, pane) in workspace.panes().iter().enumerate() {
            let is_active_pane = pane.id == active_pane_id;
            let mut tab_strip = div()
                .flex()
                .flex_row()
                .items_center()
                .h(px(32.0))
                .bg(colors.base_200)
                .border_b(CompactMetrics::HAIRLINE_BORDER)
                .border_color(colors.line)
                .overflow_hidden();

            for tab in &pane.tabs {
                let is_active_tab = pane.active_tab == Some(tab.id);
                let is_preview = tab.kind == TabKind::Preview;
                let tab_id = tab.id;

                let mut label_el = div()
                    .font_family(FONT_MONO)
                    .text_size(CompactMetrics::MONO_METADATA)
                    .font_weight(if is_active_tab && !is_preview {
                        FontWeight::MEDIUM
                    } else {
                        FontWeight::NORMAL
                    })
                    .text_color(if is_active_tab && !is_preview {
                        colors.base_content
                    } else {
                        colors.text_muted
                    })
                    .whitespace_nowrap()
                    .child(tab.title.clone());

                if is_preview {
                    label_el = label_el.italic();
                }

                let tab_bg = if is_active_tab {
                    colors.base_100
                } else {
                    Hsla::transparent_black()
                };

                let mut tab_wrapper = div()
                    .flex()
                    .flex_row()
                    .items_center()
                    .h_full()
                    .gap(px(4.0))
                    .px(px(8.0))
                    .bg(tab_bg)
                    .border_r(CompactMetrics::HAIRLINE_BORDER)
                    .border_color(colors.line);

                if is_active_tab && is_active_pane {
                    tab_wrapper = tab_wrapper.border_b(px(2.0)).border_color(colors.primary);
                }

                tab_wrapper = tab_wrapper
                    .child(
                        div()
                            .id(("shell-tab-focus", tab_id.0))
                            .flex()
                            .items_center()
                            .h_full()
                            .cursor_pointer()
                            .on_click(cx.listener(move |this, _event: &ClickEvent, _window, cx| {
                                if is_active_tab && is_preview {
                                    this.shell.keep_open();
                                } else {
                                    this.state.focus_tab(tab_id);
                                }
                                cx.notify();
                            }))
                            .child(label_el),
                    )
                    .child(
                        div()
                            .id(("shell-tab-close", tab_id.0))
                            .px(px(4.0))
                            .font_family(FONT_MONO)
                            .text_size(CompactMetrics::UPPERCASE_LABEL)
                            .text_color(colors.text_muted)
                            .cursor_pointer()
                            .on_click(cx.listener(move |this, _event: &ClickEvent, _window, cx| {
                                this.state.close_tab(tab_id);
                                cx.notify();
                            }))
                            .child("x"),
                    );

                tab_strip = tab_strip.child(tab_wrapper);
            }

            let pane_content = match pane.active_tab() {
                Some(tab) => {
                    self.resolve_screen_element(&tab.route, &tab.title, colors, window, cx)
                }
                None => empty_state(
                    "Empty pane",
                    "Open a screen from the sidebar or command palette.",
                    colors,
                )
                .into_any_element(),
            };

            let mut pane_col = div()
                .flex()
                .flex_col()
                .flex_1()
                .min_w(px(0.0))
                .min_h(px(0.0))
                .child(tab_strip)
                .child(
                    div()
                        .flex()
                        .flex_col()
                        .flex_1()
                        .min_w(px(0.0))
                        .min_h(px(0.0))
                        .p(px(16.0))
                        .child(pane_content),
                );

            if pane_idx + 1 < pane_count {
                pane_col = pane_col
                    .border_r(CompactMetrics::HAIRLINE_BORDER)
                    .border_color(colors.line);
            }

            row = row.child(pane_col);
        }

        row
    }

    fn render_status_bar(&self, layout: &ActiveLayout, colors: &GoodbaseColors) -> Div {
        let (lamp_state, realtime_label) = realtime_lamp(self.account.realtime().status());
        let mode_label = match layout {
            ActiveLayout::Standard(_) => "STANDARD".to_string(),
            ActiveLayout::Workspace(workspace) => {
                let count = workspace.all_tabs().len();
                let panes = workspace.panes().len();
                format!("WORKSPACE · {count} tabs · {panes} panes")
            }
        };

        div()
            .flex()
            .flex_row()
            .items_center()
            .justify_between()
            .h(CompactMetrics::STATUS_BAR_HEIGHT)
            .px(px(8.0))
            .bg(colors.base_200)
            .border_t(CompactMetrics::HAIRLINE_BORDER)
            .border_color(colors.line)
            .child(status_lamp(lamp_state, realtime_label, colors))
            .child(
                div()
                    .flex()
                    .flex_row()
                    .items_center()
                    .gap(px(12.0))
                    .font_family(FONT_MONO)
                    .text_size(CompactMetrics::MONO_METADATA)
                    .text_color(colors.text_muted)
                    .child(mode_label)
                    .child(self.account.account().slug.clone()),
            )
    }
}

impl Render for ShellView {
    fn render(&mut self, window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let colors = GoodbaseColors::for_app(cx);
        let layout = self.state.snapshot_layout();
        self.prune_cached_views(&layout);

        let active_key = match &layout {
            ActiveLayout::Standard(standard) => standard.current_route().map(|route| route.key),
            ActiveLayout::Workspace(workspace) => workspace.active_route().map(|route| route.key),
        };
        let active_title = match &layout {
            ActiveLayout::Standard(standard) => {
                standard.current().map(|entry| entry.title.as_str())
            }
            ActiveLayout::Workspace(workspace) => {
                workspace.active_tab().map(|tab| tab.title.as_str())
            }
        };

        let top_bar = self.render_top_bar(active_title, layout.kind(), &colors, cx);
        let sidebar = self.render_sidebar(active_key, &colors, cx);
        let main_body = match &layout {
            ActiveLayout::Standard(standard) => {
                self.render_standard_body(standard, &colors, window, cx)
            }
            ActiveLayout::Workspace(workspace) => {
                self.render_workspace_body(workspace, &colors, window, cx)
            }
        };
        let status_bar = self.render_status_bar(&layout, &colors);
        let palette_overlay = if self.state.command_palette_open() {
            Some(self.ensure_palette_view(window, cx))
        } else {
            self.clear_palette_view();
            None
        };

        let mut root = div()
            .id("goodbase-shell-view")
            .track_focus(&self.focus_handle)
            .on_key_down(cx.listener(Self::handle_key_down))
            .relative()
            .flex()
            .flex_col()
            .size_full()
            .bg(colors.base_100)
            .text_color(colors.base_content)
            .font_family(FONT_SANS)
            .child(top_bar)
            .child(
                div()
                    .flex()
                    .flex_row()
                    .flex_1()
                    .min_w(px(0.0))
                    .min_h(px(0.0))
                    .overflow_hidden()
                    .child(sidebar)
                    .child(main_body),
            )
            .child(status_bar);

        if let Some(palette) = palette_overlay {
            root = root.child(palette);
        }

        root
    }
}

fn render_stub_placeholder(title: &str, route_key: &str, colors: &GoodbaseColors) -> Div {
    div()
        .flex()
        .flex_col()
        .items_start()
        .gap(px(8.0))
        .w_full()
        .p(px(16.0))
        .rounded(CompactMetrics::PANEL_RADIUS)
        .bg(colors.base_200)
        .border(CompactMetrics::HAIRLINE_BORDER)
        .border_color(colors.line)
        .child(
            div()
                .font_family(FONT_SANS)
                .text_size(px(16.0))
                .font_weight(FontWeight::SEMIBOLD)
                .text_color(colors.base_content)
                .child(title.to_string()),
        )
        .child(
            div()
                .font_family(FONT_MONO)
                .text_size(CompactMetrics::MONO_METADATA)
                .text_color(colors.text_muted)
                .child(format!("route: {route_key}")),
        )
}

fn realtime_lamp(status: RealtimeStatus) -> (StatusLampState, &'static str) {
    match status {
        RealtimeStatus::Live => (StatusLampState::Connected, "Live"),
        RealtimeStatus::Joining => (StatusLampState::Warning, "Connecting"),
        RealtimeStatus::Recovering => (StatusLampState::Warning, "Reconnecting"),
        RealtimeStatus::Denied => (StatusLampState::Warning, "Access denied"),
        RealtimeStatus::Idle => (StatusLampState::Idle, "Idle"),
    }
}

fn account_initials(name: &str, slug: &str) -> String {
    let source = if name.trim().is_empty() { slug } else { name };
    let mut chars = source
        .split(|c: char| !c.is_alphanumeric())
        .filter(|part| !part.is_empty())
        .filter_map(|part| part.chars().next())
        .map(|c| c.to_ascii_uppercase());

    match (chars.next(), chars.next()) {
        (Some(first), Some(second)) => format!("{first}{second}"),
        (Some(first), None) => {
            let second = source
                .chars()
                .filter(|c| c.is_alphanumeric())
                .nth(1)
                .map(|c| c.to_ascii_uppercase());
            match second {
                Some(ch) => format!("{first}{ch}"),
                None => first.to_string(),
            }
        }
        _ => "GB".to_string(),
    }
}
