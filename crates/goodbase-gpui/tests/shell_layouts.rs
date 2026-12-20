extern crate gpui_kit as gpui;

use std::collections::hash_map::DefaultHasher;
use std::hash::{Hash, Hasher};
use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::task::{Context as TaskContext, Poll, Waker};

use goodbase_client::{BoxFuture, HttpMethod, HttpRequest, Transport as _};
use goodbase_gpui::layouts::{
    RouteIdentity, StandardLayoutState, TabKind, WorkspaceLayoutState, resolve_layout,
    visible_sidebar_items,
};
use goodbase_gpui::palette::OpenBehavior;
use goodbase_gpui::prelude::*;
use goodbase_gpui::realtime::RealtimeStatus;
use goodbase_gpui::shell::{
    AccountWindowRegistry, MAX_RECORDED_ACTIONS, ShellAction, WindowActivation,
};
use goodbase_gpui::storage::{SavedTab, SnapshotStore, StoragePaths, WorkspaceSnapshot};
use goodbase_gpui::testing::TestDesktop;
use gpui_kit::component::IconName;
use gpui_kit::{
    AppContext as _, Context, IntoElement, ParentElement as _, Render, TestAppContext, Window, div,
};
use serde::{Deserialize, Serialize};
use serde_json::json;

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
struct OverviewRoute;

impl Route for OverviewRoute {
    const KEY: &'static str = "base.overview";
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
struct FilesRoute;

impl Route for FilesRoute {
    const KEY: &'static str = "base.files";
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
struct NotificationsRoute;

impl Route for NotificationsRoute {
    const KEY: &'static str = "base.notifications";
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
struct SettingsRoute;

impl Route for SettingsRoute {
    const KEY: &'static str = "base.settings";
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
struct ItemRoute {
    id: u64,
    tab: String,
}

impl Route for ItemRoute {
    const KEY: &'static str = "app.item";
}

struct LiveItemView {
    route: ItemRoute,
    renders: Arc<AtomicUsize>,
}

impl Render for LiveItemView {
    fn render(&mut self, _window: &mut Window, _cx: &mut Context<Self>) -> impl IntoElement {
        self.renders.fetch_add(1, Ordering::Relaxed);
        div().child(format!("Item #{} ({})", self.route.id, self.route.tab))
    }
}

fn sample_app(policy: LayoutPolicy, renders: Arc<AtomicUsize>) -> DesktopApp {
    let mut app = DesktopApp::new();
    app.brand("Goodbase", "GB")
        .layouts(policy)
        .home::<OverviewRoute>()
        .screen(
            Screen::<OverviewRoute>::stub()
                .title("Overview")
                .sidebar("Overview", IconName::LayoutDashboard)
                .section("Workspace")
                .order(0),
        )
        .screen(
            Screen::<NotificationsRoute>::stub()
                .title("Notifications")
                .sidebar("Notifications", IconName::Bell)
                .section("Workspace")
                .order(10)
                .scope("api:read"),
        )
        .screen(
            Screen::<FilesRoute>::stub()
                .title("Files")
                .sidebar("Files", IconName::Folder)
                .section("Workspace")
                .order(20)
                .permission("files:view")
                .scope("api:read"),
        )
        .screen(
            Screen::<SettingsRoute>::stub()
                .title("Settings")
                .sidebar("Settings", IconName::Settings)
                .section("Admin")
                .order(90)
                .permission("account:manage"),
        )
        .screen(
            Screen::<ItemRoute>::new(move |route, _account, _shell, _window, cx| {
                let renders = Arc::clone(&renders);
                cx.new(move |_| LiveItemView { route, renders })
            })
            .title("Item"),
        );
    app
}

fn route_hash(route: &RouteIdentity) -> u64 {
    let mut hasher = DefaultHasher::new();
    route.hash(&mut hasher);
    hasher.finish()
}

fn poll_ready<T>(mut future: BoxFuture<'_, T>) -> T {
    let mut cx = TaskContext::from_waker(Waker::noop());
    match future.as_mut().poll(&mut cx) {
        Poll::Ready(value) => value,
        Poll::Pending => panic!("expected StubTransport future to resolve immediately"),
    }
}

#[test]
fn one_window_per_account_registry_focuses_existing_and_releases_resources() {
    let registry = AccountWindowRegistry::new();
    let released = Arc::new(AtomicUsize::new(0));

    let r1 = Arc::clone(&released);
    let first = registry.open_or_focus_with_cleanup("acme", move || {
        r1.fetch_add(1, Ordering::SeqCst);
    });
    assert!(first.is_opened());
    let acme_id = first.window_id();
    assert_eq!(registry.open_count(), 1);
    assert_eq!(registry.last_active_slug().as_deref(), Some("acme"));

    let r_dup = Arc::clone(&released);
    let duplicate = registry.open_or_focus_with_cleanup("acme", move || {
        r_dup.fetch_add(100, Ordering::SeqCst);
    });
    assert_eq!(duplicate, WindowActivation::Focused(acme_id));
    assert_eq!(registry.open_count(), 1);
    assert_eq!(released.load(Ordering::SeqCst), 0);

    let r2 = Arc::clone(&released);
    let beta = registry.open_or_focus_with_cleanup("beta", move || {
        r2.fetch_add(1, Ordering::SeqCst);
    });
    assert!(beta.is_opened());
    assert_ne!(beta.window_id(), acme_id);
    assert_eq!(registry.open_count(), 2);
    assert_eq!(registry.last_active_slug().as_deref(), Some("beta"));

    assert_eq!(
        registry.open_or_focus("acme"),
        WindowActivation::Focused(acme_id)
    );
    assert_eq!(registry.last_active_slug().as_deref(), Some("acme"));

    assert_eq!(registry.close("acme"), Some(acme_id));
    assert_eq!(released.load(Ordering::SeqCst), 1);
    assert!(!registry.is_open("acme"));
    assert_eq!(registry.open_count(), 1);
    assert_eq!(registry.last_active_slug().as_deref(), Some("beta"));

    let closed = registry.close_all();
    assert_eq!(closed, vec!["beta".to_string()]);
    assert_eq!(released.load(Ordering::SeqCst), 2);
    assert_eq!(registry.open_count(), 0);
    assert_eq!(registry.last_active_slug(), None);
}

#[test]
fn account_context_reactive_access_updates_across_clones() {
    let desktop = TestDesktop::new(DesktopApp::new());
    let (account, _shell) = desktop.account_context("acme", ["files:view".into()], []);
    let clone = account.clone();

    let notified = Arc::new(AtomicUsize::new(0));
    let notified_cb = Arc::clone(&notified);
    let sub_id = account.subscribe_access(move |snapshot| {
        assert!(!snapshot.is_owner);
        assert!(snapshot.permissions.contains("account:manage"));
        assert!(snapshot.scopes.contains("api:read"));
        notified_cb.fetch_add(1, Ordering::SeqCst);
    });

    assert!(clone.is_owner());
    assert!(clone.can("files:view"));
    assert!(!clone.has_scope("api:read"));

    let version = account.update_access(
        false,
        ["account:manage".to_string()],
        ["api:read".to_string()],
    );
    assert_eq!(version, 1);
    assert_eq!(clone.access_version(), 1);
    assert!(!clone.is_owner());
    assert!(!clone.can("files:view"));
    assert!(clone.can("account:manage"));
    assert!(clone.has_scope("api:read"));
    assert_eq!(notified.load(Ordering::SeqCst), 1);

    assert!(account.unsubscribe_access(sub_id));
}

#[test]
fn route_identity_canonical_equality_and_hashing() {
    let left = RouteIdentity::new(
        "app.item",
        json!({ "b": 2, "a": [1, { "y": true, "x": "ok" }] }),
    );
    let right = RouteIdentity::new(
        "app.item",
        json!({ "a": [1, { "x": "ok", "y": true }], "b": 2 }),
    );
    let different = RouteIdentity::new("app.item", json!({ "a": [2], "b": 2 }));

    assert_eq!(left, right);
    assert_eq!(route_hash(&left), route_hash(&right));
    assert_ne!(left, different);
}

#[test]
fn standard_layout_navigation_and_back_history() {
    let mut state = StandardLayoutState::new(None);
    let overview = RouteIdentity::unit(OverviewRoute::KEY);
    let files = RouteIdentity::unit(FilesRoute::KEY);
    let item = RouteIdentity::from_route(&ItemRoute {
        id: 7,
        tab: "details".to_string(),
    })
    .expect("serialize route");

    state.open(overview.clone(), "Overview");
    assert_eq!(state.current_route(), Some(&overview));
    assert!(!state.can_go_back());

    state.open(overview.clone(), "Overview Updated");
    assert!(!state.can_go_back());
    assert_eq!(
        state.current().map(|entry| entry.title.as_str()),
        Some("Overview Updated")
    );

    state.open(files.clone(), "Files");
    state.open(item.clone(), "Item 7");
    assert_eq!(state.history().len(), 2);
    assert!(state.set_title("Item #7"));
    assert_eq!(
        state.current().map(|entry| entry.title.as_str()),
        Some("Item #7")
    );

    assert_eq!(state.back().map(|e| &e.route), Some(&files));
    assert_eq!(state.back().map(|e| &e.route), Some(&overview));
    assert!(state.back().is_none());

    let closed = state.close().expect("close current route");
    assert_eq!(closed.route, overview);
    assert!(state.current().is_none());
}

#[test]
fn workspace_preview_reuse_kept_promotion_deduplication_and_splits() {
    let mut ws = WorkspaceLayoutState::new();
    let overview = RouteIdentity::unit(OverviewRoute::KEY);
    let files = RouteIdentity::unit(FilesRoute::KEY);
    let notifications = RouteIdentity::unit(NotificationsRoute::KEY);
    let item_1 = RouteIdentity::from_route(&ItemRoute {
        id: 1,
        tab: "a".to_string(),
    })
    .expect("serialize item 1");
    let item_2 = RouteIdentity::from_route(&ItemRoute {
        id: 2,
        tab: "b".to_string(),
    })
    .expect("serialize item 2");

    let overview_id = ws.open_kept(overview.clone(), "Overview");
    assert_eq!(ws.kept_tabs().len(), 1);
    assert!(ws.preview_tab().is_none());

    let preview_files = ws.open(files.clone(), "Files");
    assert_eq!(ws.active_route(), Some(&files));
    assert_eq!(ws.active_tab().map(|t| t.kind), Some(TabKind::Preview));
    assert_eq!(ws.preview_tab().map(|t| t.id), Some(preview_files));
    assert_eq!(ws.active_pane().tabs.len(), 2);

    let preview_notifs = ws.open(notifications.clone(), "Notifications");
    assert_ne!(preview_notifs, preview_files);
    assert_eq!(ws.active_route(), Some(&notifications));
    assert_eq!(ws.preview_tab().map(|t| &t.route), Some(&notifications));
    assert_eq!(ws.active_pane().tabs.len(), 2);

    assert!(ws.keep_open());
    assert!(!ws.keep_open());
    assert_eq!(ws.active_tab().map(|t| t.kind), Some(TabKind::Kept));
    assert!(ws.preview_tab().is_none());
    assert_eq!(ws.kept_tabs().len(), 2);

    let focused = ws.open(overview.clone(), "Overview");
    assert_eq!(focused, overview_id);
    assert_eq!(ws.active_route(), Some(&overview));
    assert!(ws.preview_tab().is_none());
    assert_eq!(ws.active_pane().tabs.len(), 2);

    let preview_item_1 = ws.open(item_1.clone(), "Item 1");
    assert_eq!(ws.preview_tab().map(|t| t.id), Some(preview_item_1));
    let promoted = ws.open_kept(item_1.clone(), "Item 1");
    assert_eq!(promoted, preview_item_1);
    assert!(ws.preview_tab().is_none());
    assert_eq!(ws.kept_tabs().len(), 3);

    let pane_1 = ws.active_pane_id();
    let pane_2 = ws.split_pane();
    assert_ne!(pane_1, pane_2);
    assert_eq!(ws.panes().len(), 2);
    assert_eq!(ws.active_pane_id(), pane_2);

    ws.open_kept(item_2.clone(), "Item 2");
    assert_eq!(ws.active_route(), Some(&item_2));

    ws.open(overview.clone(), "Overview");
    assert_eq!(ws.active_pane_id(), pane_1);
    assert_eq!(ws.active_route(), Some(&overview));

    assert!(ws.close_pane(pane_2));
    assert_eq!(ws.panes().len(), 1);
    assert!(!ws.close_pane(pane_1));
}

#[test]
fn workspace_snapshot_drops_previews_and_filters_disabled_or_unpermitted_screens() {
    let renders = Arc::new(AtomicUsize::new(0));
    let full_app = sample_app(LayoutPolicy::WorkspaceOnly, Arc::clone(&renders));
    let desktop = TestDesktop::workspace(full_app);
    let (admin_account, _) = desktop.account_context(
        "acme",
        ["files:view".into(), "account:manage".into()],
        ["api:read".into()],
    );

    let mut ws = WorkspaceLayoutState::with_home(desktop.app(), &admin_account);
    ws.open_kept(RouteIdentity::unit(FilesRoute::KEY), "Files");
    ws.open_kept(RouteIdentity::unit(SettingsRoute::KEY), "Settings");
    ws.open(
        RouteIdentity::unit(NotificationsRoute::KEY),
        "Notifications",
    );
    assert!(ws.preview_tab().is_some());

    let snapshot = ws.to_snapshot();
    let saved_keys: Vec<&str> = snapshot
        .kept_tabs
        .iter()
        .map(|tab| tab.route_key.as_str())
        .collect();
    assert_eq!(
        saved_keys,
        vec![OverviewRoute::KEY, FilesRoute::KEY, SettingsRoute::KEY]
    );

    let mut restricted_app = sample_app(LayoutPolicy::WorkspaceOnly, Arc::clone(&renders));
    restricted_app.disable_screen::<FilesRoute>();
    let restricted_desktop = TestDesktop::workspace(restricted_app);
    let (limited_account, _) = restricted_desktop.account_context("acme", [], ["api:read".into()]);

    let restored =
        WorkspaceLayoutState::from_snapshot(&snapshot, restricted_desktop.app(), &limited_account);
    let restored_keys: Vec<&str> = restored.kept_tabs().iter().map(|t| t.route.key).collect();
    assert_eq!(restored_keys, vec![OverviewRoute::KEY]);

    let all_filtered = WorkspaceSnapshot::new(vec![
        SavedTab {
            route_key: FilesRoute::KEY.to_string(),
            params: serde_json::Value::Null,
        },
        SavedTab {
            route_key: SettingsRoute::KEY.to_string(),
            params: serde_json::Value::Null,
        },
        SavedTab {
            route_key: "app.deleted_screen".to_string(),
            params: serde_json::Value::Null,
        },
    ]);
    let fallback = WorkspaceLayoutState::from_snapshot(
        &all_filtered,
        restricted_desktop.app(),
        &limited_account,
    );
    let fallback_keys: Vec<&str> = fallback.kept_tabs().iter().map(|t| t.route.key).collect();
    assert_eq!(fallback_keys, vec![OverviewRoute::KEY]);
}

#[test]
fn layout_policy_and_sidebar_filtering_sorting() {
    assert_eq!(
        resolve_layout(LayoutPolicy::StandardOnly, Some(Layout::Workspace)),
        Layout::Standard
    );
    assert_eq!(
        resolve_layout(LayoutPolicy::WorkspaceOnly, Some(Layout::Standard)),
        Layout::Workspace
    );
    assert_eq!(
        resolve_layout(
            LayoutPolicy::user_selectable(Layout::Standard),
            Some(Layout::Workspace),
        ),
        Layout::Workspace
    );

    let renders = Arc::new(AtomicUsize::new(0));
    let app = sample_app(LayoutPolicy::StandardOnly, renders);
    let desktop = TestDesktop::standard(app);

    let (limited, _) = desktop.account_context("acme", [], ["api:read".into()]);
    let limited_keys: Vec<&str> = visible_sidebar_items(desktop.app(), &limited)
        .into_iter()
        .map(|item| item.key)
        .collect();
    assert_eq!(
        limited_keys,
        vec![OverviewRoute::KEY, NotificationsRoute::KEY]
    );

    let (full, _) = desktop.account_context(
        "acme",
        ["files:view".into(), "account:manage".into()],
        ["api:read".into()],
    );
    let full_keys: Vec<&str> = visible_sidebar_items(desktop.app(), &full)
        .into_iter()
        .map(|item| item.key)
        .collect();
    assert_eq!(
        full_keys,
        vec![
            SettingsRoute::KEY,
            OverviewRoute::KEY,
            NotificationsRoute::KEY,
            FilesRoute::KEY,
        ]
    );
}

#[test]
fn shell_context_caps_recorded_actions_and_drops_oldest() {
    let shell = ShellContext::new();
    for i in 0..(MAX_RECORDED_ACTIONS + 25) {
        shell.set_title(format!("Title {i}"));
    }

    let actions = shell.recorded_actions();
    assert_eq!(actions.len(), MAX_RECORDED_ACTIONS);
    assert_eq!(
        actions.first(),
        Some(&ShellAction::SetTitle("Title 25".to_string()))
    );
    assert_eq!(
        actions.last(),
        Some(&ShellAction::SetTitle(format!(
            "Title {}",
            MAX_RECORDED_ACTIONS + 24
        )))
    );
}

#[gpui_kit::test]
fn shell_view_draws_cleanly_in_standard_mode_and_hides_unpermitted_sidebar_items(
    cx: &mut TestAppContext,
) {
    cx.update(gpui_kit::init);

    let renders = Arc::new(AtomicUsize::new(0));
    let app = sample_app(LayoutPolicy::StandardOnly, Arc::clone(&renders));
    let desktop = TestDesktop::standard(app)
        .stub_json(HttpMethod::Get, "/api/v1/health", json!({ "ok": true }))
        .stub_status(HttpMethod::Delete, "/api/v1/items/1", 204, b"");

    let response = poll_ready(desktop.transport().send(HttpRequest {
        method: HttpMethod::Delete,
        path: "/api/v1/items/1".to_string(),
        headers: Vec::new(),
        body: None,
    }))
    .expect("stubbed status response");
    assert_eq!(response.status, 204);

    let win = desktop.open_account_window("acme", [], ["api:read".into()], cx);
    assert_eq!(win.layout(), Layout::Standard);
    assert!(!win.set_layout(Layout::Workspace));
    assert_eq!(
        win.visible_sidebar_keys(),
        vec![OverviewRoute::KEY, NotificationsRoute::KEY]
    );
    assert_eq!(win.active_route().map(|r| r.key), Some(OverviewRoute::KEY));

    win.open(FilesRoute);
    assert_eq!(win.active_route().map(|r| r.key), Some(OverviewRoute::KEY));

    win.open(ItemRoute {
        id: 42,
        tab: "main".to_string(),
    });
    assert_eq!(win.active_route().map(|r| r.key), Some(ItemRoute::KEY));
    assert!(win.shell().recorded_actions().iter().any(|action| matches!(
        action,
        ShellAction::Open {
            key: ItemRoute::KEY,
            ..
        }
    )));

    win.account().realtime().set_status(RealtimeStatus::Live);

    let (_root, visual_cx) = cx.add_window_view(|window, cx| win.build_root(window, cx));
    visual_cx.update(|window, cx| window.draw(cx).clear(cx));
    assert!(renders.load(Ordering::Relaxed) >= 1);

    win.back();
    assert_eq!(win.active_route().map(|r| r.key), Some(OverviewRoute::KEY));
    visual_cx.update(|window, cx| {
        win.sync(cx);
        window.draw(cx).clear(cx);
    });
}

#[gpui_kit::test]
fn shell_view_draws_cleanly_in_workspace_mode_with_tabs_splits_and_snapshot_roundtrip(
    cx: &mut TestAppContext,
) {
    cx.update(gpui_kit::init);

    let renders = Arc::new(AtomicUsize::new(0));
    let app = sample_app(
        LayoutPolicy::user_selectable(Layout::Workspace),
        Arc::clone(&renders),
    );
    let desktop = TestDesktop::workspace(app);

    let win = desktop.open_account_window("acme", ["files:view".into()], ["api:read".into()], cx);
    assert_eq!(win.layout(), Layout::Workspace);
    assert_eq!(
        win.visible_sidebar_keys(),
        vec![OverviewRoute::KEY, NotificationsRoute::KEY, FilesRoute::KEY]
    );

    win.open(NotificationsRoute);
    assert_eq!(
        win.preview_tab().map(|tab| tab.route.key),
        Some(NotificationsRoute::KEY)
    );
    win.open(FilesRoute);
    assert_eq!(
        win.preview_tab().map(|tab| tab.route.key),
        Some(FilesRoute::KEY)
    );

    let second_pane = win.split_pane().expect("split pane in workspace mode");
    assert_eq!(win.panes().len(), 2);
    win.open_kept(ItemRoute {
        id: 99,
        tab: "logs".to_string(),
    });

    let (_root, visual_cx) = cx.add_window_view(|window, cx| win.build_root(window, cx));
    visual_cx.update(|window, cx| window.draw(cx).clear(cx));
    assert!(renders.load(Ordering::Relaxed) >= 1);

    win.account().update_access(false, [], ["api:read".into()]);
    assert_eq!(
        win.visible_sidebar_keys(),
        vec![OverviewRoute::KEY, NotificationsRoute::KEY]
    );
    visual_cx.update(|window, cx| {
        win.sync(cx);
        window.draw(cx).clear(cx);
    });

    let temp_dir = std::env::temp_dir().join(format!(
        "goodbase-shell-layouts-test-{}",
        std::process::id()
    ));
    let store = SnapshotStore::new(StoragePaths::in_dir(&temp_dir));
    let saved = win
        .save_snapshot_to_store(&store, "https://app.goodbase.test")
        .expect("save snapshot")
        .expect("workspace snapshot");
    let saved_keys: Vec<&str> = saved
        .kept_tabs
        .iter()
        .map(|tab| tab.route_key.as_str())
        .collect();
    assert_eq!(saved_keys, vec![OverviewRoute::KEY, ItemRoute::KEY]);

    assert!(win.close_pane(second_pane));
    assert!(win.restore_snapshot_from_store(&store, "https://app.goodbase.test"));
    let restored_keys: Vec<&str> = win.kept_tabs().iter().map(|t| t.route.key).collect();
    assert_eq!(restored_keys, vec![OverviewRoute::KEY, ItemRoute::KEY]);

    assert!(win.set_layout(Layout::Standard));
    assert_eq!(win.layout(), Layout::Standard);
    visual_cx.update(|window, cx| {
        win.sync(cx);
        window.draw(cx).clear(cx);
    });

    let _ = std::fs::remove_dir_all(&temp_dir);
    assert!(win.close_window().is_some());
    assert_eq!(desktop.registry().open_count(), 0);
}

#[gpui_kit::test]
fn shell_view_notifies_on_child_navigation_and_hosts_command_palette(cx: &mut TestAppContext) {
    cx.update(gpui_kit::init);

    let renders = Arc::new(AtomicUsize::new(0));
    let app = sample_app(LayoutPolicy::StandardOnly, Arc::clone(&renders));
    let desktop = TestDesktop::standard(app);
    let win = desktop.open_account_window("acme", ["files:view".into()], ["api:read".into()], cx);

    let notifications = Arc::new(AtomicUsize::new(0));
    let notifications_cb = Arc::clone(&notifications);
    let shell_view = win.shell_view().clone();
    let _observer = cx.update(|cx| {
        cx.observe(&shell_view, move |_, _| {
            notifications_cb.fetch_add(1, Ordering::SeqCst);
        })
    });

    let (_root, visual_cx) = cx.add_window_view(|window, cx| win.build_root(window, cx));
    visual_cx.update(|window, cx| window.draw(cx).clear(cx));

    let before = notifications.load(Ordering::SeqCst);
    win.shell().open(ItemRoute {
        id: 11,
        tab: "child".to_string(),
    });
    visual_cx.run_until_parked();
    assert!(notifications.load(Ordering::SeqCst) > before);
    assert_eq!(win.active_route().map(|r| r.key), Some(ItemRoute::KEY));

    win.shell().open_command_palette();
    visual_cx.run_until_parked();
    assert!(win.state().command_palette_open());

    visual_cx.update(|window, cx| window.draw(cx).clear(cx));

    let palette_view = visual_cx.update(|_window, cx| {
        win.shell_view()
            .read(cx)
            .palette_view()
            .cloned()
            .expect("command palette mounted inside ShellView")
    });

    visual_cx.update(|window, cx| {
        palette_view.update(cx, |view, cx| {
            let _ = view.set_query("Files", cx);
            let activation = view
                .activate(OpenBehavior::Preview, cx)
                .expect("Files palette item activates");
            assert_eq!(activation.item.title, "Go to Files");
        });
        window.draw(cx).clear(cx);
    });
    visual_cx.run_until_parked();

    assert!(!win.state().command_palette_open());
    assert_eq!(win.active_route().map(|r| r.key), Some(FilesRoute::KEY));
    let palette_still_mounted =
        visual_cx.update(|_window, cx| win.shell_view().read(cx).palette_view().is_some());
    assert!(!palette_still_mounted);
}
