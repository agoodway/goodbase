//! Reusable headless `#[gpui_kit::test]` harness for starter and product screens.

use std::rc::Rc;
use std::sync::Arc;

use goodbase_client::{Account, Client, HttpMethod, HttpResponse, StubTransport, User};
use gpui_kit::component::Root;
use gpui_kit::{AppContext, Context, Entity, Window};

use crate::layouts::{
    PaneId, PaneState, RouteIdentity, ShellStateHandle, ShellView, SidebarItem, TabEntry,
    visible_sidebar_items,
};
use crate::queries::QueryClient;
use crate::realtime::AccountRealtime;
use crate::shell::{
    AccountAccessSnapshot, AccountContext, AccountContextConfig, AccountWindowId,
    AccountWindowRegistry, ShellContext, WindowActivation,
};
use crate::storage::{AccountPreferences, SnapshotStore, StorageError, WorkspaceSnapshot};
use crate::{DesktopApp, Layout, LayoutPolicy, Route};

/// Headless desktop test harness backed by [`StubTransport`] and in-memory state.
pub struct TestDesktop {
    app: Rc<DesktopApp>,
    transport: Arc<StubTransport>,
    requested_layout: Option<Layout>,
    registry: AccountWindowRegistry,
}

impl TestDesktop {
    pub fn new(app: DesktopApp) -> Self {
        Self {
            app: Rc::new(app),
            transport: Arc::new(StubTransport::new()),
            requested_layout: None,
            registry: AccountWindowRegistry::new(),
        }
    }

    /// Creates a harness configured to launch account windows in [`Layout::Standard`].
    pub fn standard(mut app: DesktopApp) -> Self {
        let policy = match app.layout_policy() {
            LayoutPolicy::UserSelectable { .. } => LayoutPolicy::user_selectable(Layout::Standard),
            LayoutPolicy::StandardOnly | LayoutPolicy::WorkspaceOnly => LayoutPolicy::StandardOnly,
        };
        app.layouts(policy);
        Self {
            app: Rc::new(app),
            transport: Arc::new(StubTransport::new()),
            requested_layout: Some(Layout::Standard),
            registry: AccountWindowRegistry::new(),
        }
    }

    /// Creates a harness configured to launch account windows in [`Layout::Workspace`].
    pub fn workspace(mut app: DesktopApp) -> Self {
        let policy = match app.layout_policy() {
            LayoutPolicy::UserSelectable { .. } => LayoutPolicy::user_selectable(Layout::Workspace),
            LayoutPolicy::StandardOnly | LayoutPolicy::WorkspaceOnly => LayoutPolicy::WorkspaceOnly,
        };
        app.layouts(policy);
        Self {
            app: Rc::new(app),
            transport: Arc::new(StubTransport::new()),
            requested_layout: Some(Layout::Workspace),
            registry: AccountWindowRegistry::new(),
        }
    }

    pub fn stub_json(
        self,
        method: HttpMethod,
        path: impl Into<String>,
        body: serde_json::Value,
    ) -> Self {
        self.transport.stub_json(method, path, body);
        self
    }

    pub fn stub_status(
        self,
        method: HttpMethod,
        path: impl Into<String>,
        status: u16,
        body: impl Into<Vec<u8>>,
    ) -> Self {
        self.transport.stub_status(method, path, status, body);
        self
    }

    pub fn stub_response(
        self,
        method: HttpMethod,
        path: impl Into<String>,
        response: HttpResponse,
    ) -> Self {
        self.transport.stub_response(method, path, response);
        self
    }

    pub fn app(&self) -> &DesktopApp {
        &self.app
    }

    pub fn transport(&self) -> &Arc<StubTransport> {
        &self.transport
    }

    pub fn registry(&self) -> &AccountWindowRegistry {
        &self.registry
    }

    pub fn account_context(
        &self,
        account_slug: impl Into<String>,
        permissions: impl IntoIterator<Item = String>,
        scopes: impl IntoIterator<Item = String>,
    ) -> (AccountContext, ShellContext) {
        let slug = account_slug.into();
        let account_id = format!("acc_{slug}");
        let client = Client::new("https://app.goodbase.test", self.transport.clone())
            .for_account(slug.clone());
        let user = User {
            id: "usr_test".to_string(),
            email: "jamie@example.com".to_string(),
            time_zone: Some("UTC".to_string()),
        };
        let account = Account {
            id: account_id.clone(),
            name: slug.clone(),
            slug: slug.clone(),
            time_zone: Some("UTC".to_string()),
            owner: true,
        };
        let account_ctx = AccountContext::from_config(AccountContextConfig {
            user,
            account,
            access: AccountAccessSnapshot::new(true, permissions, scopes),
            client,
            queries: QueryClient::new(),
            realtime: AccountRealtime::in_memory(slug, account_id),
            preferences: AccountPreferences::new(),
        });
        (account_ctx, ShellContext::new())
    }

    /// Opens an account window inside a GPUI [`AppContext`] (including
    /// `TestAppContext` from `#[gpui_kit::test]`) with live layout dispatch and
    /// a real [`ShellView`] entity ready to mount inside `Root::new`.
    pub fn open_account_window<C: AppContext>(
        &self,
        account_slug: impl Into<String>,
        permissions: impl IntoIterator<Item = String>,
        scopes: impl IntoIterator<Item = String>,
        cx: &mut C,
    ) -> TestAccountWindow {
        self.open_account_window_inner(account_slug.into(), permissions, scopes, None, cx)
    }

    /// Opens an account window initialized from a persisted [`WorkspaceSnapshot`].
    pub fn open_account_window_from_snapshot<C: AppContext>(
        &self,
        account_slug: impl Into<String>,
        permissions: impl IntoIterator<Item = String>,
        scopes: impl IntoIterator<Item = String>,
        snapshot: &WorkspaceSnapshot,
        cx: &mut C,
    ) -> TestAccountWindow {
        self.open_account_window_inner(account_slug.into(), permissions, scopes, Some(snapshot), cx)
    }

    fn open_account_window_inner<C: AppContext>(
        &self,
        slug: String,
        permissions: impl IntoIterator<Item = String>,
        scopes: impl IntoIterator<Item = String>,
        snapshot: Option<&WorkspaceSnapshot>,
        cx: &mut C,
    ) -> TestAccountWindow {
        let (account, shell) = self.account_context(slug.clone(), permissions, scopes);
        let state = ShellStateHandle::new(
            &self.app,
            account.clone(),
            self.requested_layout,
            snapshot,
            Some(self.registry.clone()),
        );
        state.bind_shell(&shell);

        let shell_for_close = shell.clone();
        let activation = self
            .registry
            .open_or_focus_with_cleanup(slug.clone(), move || {
                shell_for_close.clear_dispatcher();
            });

        let app = Rc::clone(&self.app);
        let account_for_view = account.clone();
        let shell_for_view = shell.clone();
        let state_for_view = state.clone();
        let shell_view = cx.new(move |cx| {
            ShellView::with_state(app, account_for_view, shell_for_view, state_for_view, cx)
        });

        TestAccountWindow {
            app: Rc::clone(&self.app),
            registry: self.registry.clone(),
            slug,
            activation,
            account,
            shell,
            state,
            shell_view,
        }
    }
}

/// Interactive handle to one open headless account window created by [`TestDesktop`].
pub struct TestAccountWindow {
    app: Rc<DesktopApp>,
    registry: AccountWindowRegistry,
    slug: String,
    activation: WindowActivation,
    account: AccountContext,
    shell: ShellContext,
    state: ShellStateHandle,
    shell_view: Entity<ShellView>,
}

impl TestAccountWindow {
    pub fn window_id(&self) -> AccountWindowId {
        self.activation.window_id()
    }

    pub fn activation(&self) -> WindowActivation {
        self.activation
    }

    pub fn account(&self) -> &AccountContext {
        &self.account
    }

    pub fn shell(&self) -> &ShellContext {
        &self.shell
    }

    pub fn state(&self) -> &ShellStateHandle {
        &self.state
    }

    pub fn shell_view(&self) -> &Entity<ShellView> {
        &self.shell_view
    }

    /// Mounts this window's [`ShellView`] inside a `gpui_kit::component::Root`
    /// for headless drawing via `cx.add_window_view(|window, cx| win.build_root(window, cx))`.
    pub fn build_root(&self, window: &mut Window, cx: &mut Context<Root>) -> Root {
        Root::new(self.shell_view.clone(), window, cx)
    }

    /// Notifies the mounted [`ShellView`] entity so the next `window.draw(cx)`
    /// reflects navigation or permission changes made through the harness.
    pub fn sync<C: AppContext>(&self, cx: &mut C) {
        cx.update_entity(&self.shell_view, |view, cx| {
            view.refresh(cx);
        });
    }

    pub fn layout(&self) -> Layout {
        self.state.layout()
    }

    pub fn set_layout(&self, layout: Layout) -> bool {
        self.state.set_layout(layout)
    }

    pub fn open<R: Route>(&self, route: R) {
        self.shell.open(route);
    }

    pub fn open_kept<R: Route>(&self, route: R) {
        self.shell.open_kept(route);
    }

    pub fn keep_open(&self) {
        self.shell.keep_open();
    }

    pub fn back(&self) {
        self.shell.back();
    }

    pub fn close(&self) {
        self.shell.close();
    }

    pub fn set_title(&self, title: impl Into<String>) {
        self.shell.set_title(title);
    }

    pub fn split_pane(&self) -> Option<PaneId> {
        self.state.split_pane()
    }

    pub fn close_pane(&self, pane_id: PaneId) -> bool {
        self.state.close_pane(pane_id)
    }

    pub fn active_route(&self) -> Option<RouteIdentity> {
        self.state.active_route()
    }

    pub fn active_title(&self) -> Option<String> {
        self.state.active_title()
    }

    pub fn kept_tabs(&self) -> Vec<TabEntry> {
        self.state.kept_tabs()
    }

    pub fn preview_tab(&self) -> Option<TabEntry> {
        self.state.preview_tab()
    }

    pub fn panes(&self) -> Vec<PaneState> {
        self.state.panes()
    }

    pub fn visible_sidebar_items(&self) -> Vec<SidebarItem> {
        visible_sidebar_items(&self.app, &self.account)
    }

    pub fn visible_sidebar_keys(&self) -> Vec<&'static str> {
        self.visible_sidebar_items()
            .into_iter()
            .map(|item| item.key)
            .collect()
    }

    pub fn save_snapshot(&self) -> Option<WorkspaceSnapshot> {
        self.state.to_snapshot()
    }

    pub fn restore_snapshot(&self, snapshot: &WorkspaceSnapshot) -> bool {
        self.state.restore_snapshot(snapshot)
    }

    pub fn save_snapshot_to_store(
        &self,
        store: &SnapshotStore,
        server_origin: &str,
    ) -> Result<Option<WorkspaceSnapshot>, StorageError> {
        let Some(snapshot) = self.save_snapshot() else {
            return Ok(None);
        };
        store.save_workspace_snapshot(
            server_origin,
            &self.account.user().id,
            &self.account.account().slug,
            &snapshot,
        )?;
        Ok(Some(snapshot))
    }

    pub fn restore_snapshot_from_store(&self, store: &SnapshotStore, server_origin: &str) -> bool {
        let Some(snapshot) = store.load_workspace_snapshot(
            server_origin,
            &self.account.user().id,
            &self.account.account().slug,
        ) else {
            return false;
        };
        self.restore_snapshot(&snapshot)
    }

    /// Closes this account window in the harness registry and runs its cleanup hooks.
    pub fn close_window(&self) -> Option<AccountWindowId> {
        self.registry.close(&self.slug)
    }
}
