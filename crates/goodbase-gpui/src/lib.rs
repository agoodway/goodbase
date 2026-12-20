//! Upstream Goodbase GPUI desktop runtime and public developer API.

extern crate gpui_kit as gpui;

use std::any::Any;
use std::collections::{BTreeMap, HashSet};
use std::hash::Hash;
use std::sync::{Arc, OnceLock};

use goodbase_client::{ApiError, BoxFuture};
use gpui_kit::component::IconName;
use gpui_kit::{
    AnyView, App, AppContext as _, Context, Entity, EventEmitter, Render, Subscription, Window,
};
use serde::Serialize;
use serde::de::DeserializeOwned;

pub(crate) fn shared_tokio_handle() -> &'static tokio::runtime::Handle {
    static RUNTIME: OnceLock<tokio::runtime::Runtime> = OnceLock::new();
    RUNTIME
        .get_or_init(|| {
            tokio::runtime::Builder::new_multi_thread()
                .worker_threads(2)
                .thread_name("goodbase-gpui-tokio")
                .enable_all()
                .build()
                .expect("initialize shared goodbase-gpui Tokio runtime")
        })
        .handle()
}

pub mod auth;
pub mod deep_links;
pub mod layouts;
pub mod notifications_os;
pub mod onboarding;
pub mod palette;
pub mod plugins;
pub mod queries;
pub mod realtime;
pub mod shell;
pub mod sign_in;
pub mod storage;
pub mod testing;
pub mod ui;
pub mod updater;

pub mod prelude {
    pub use crate::onboarding::{Onboarding, OnboardingEvent};
    pub use crate::queries::{FetchStatus, Query, QueryClient, QueryHandle, QueryState};
    pub use crate::realtime::{AccountRealtime, InvalidationEvent, RealtimeStatus};
    pub use crate::shell::{AccountContext, ShellContext};
    pub use crate::storage::{AccountPreferences, AppPreferences, WorkspaceSnapshot};
    pub use crate::{
        Brand, Command, DesktopApp, Layout, LayoutPolicy, Route, Screen, SearchProvider,
        SearchResultItem, ServerPolicy, SettingsSection, SidebarEntry,
    };
    pub use gpui_kit::component::IconName;
}

/// Product brand shown in the welcome window, title bar, and about dialog.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Brand {
    pub name: String,
    pub mark: String,
}

impl Default for Brand {
    fn default() -> Self {
        Self {
            name: "Goodbase".to_string(),
            mark: "GB".to_string(),
        }
    }
}

/// Controls how the desktop app chooses its Goodbase server URL.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ServerPolicy {
    Fixed(String),
    Configurable { default: String },
    AskOnLaunch,
}

impl ServerPolicy {
    pub fn fixed(url: impl Into<String>) -> Self {
        Self::Fixed(url.into())
    }

    pub fn configurable(default: impl Into<String>) -> Self {
        Self::Configurable {
            default: default.into(),
        }
    }
}

/// Active shell layout inside an account window.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum Layout {
    #[default]
    Standard,
    Workspace,
}

/// Controls which shell layouts a product exposes to its users.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum LayoutPolicy {
    #[default]
    StandardOnly,
    WorkspaceOnly,
    UserSelectable {
        default: Layout,
    },
}

impl LayoutPolicy {
    pub fn user_selectable(default: Layout) -> Self {
        Self::UserSelectable { default }
    }
}

/// Typed navigation identity shared across in-app routing, tab deduplication,
/// Workspace layout snapshots, and OS deep links.
pub trait Route: Clone + Eq + Hash + Serialize + DeserializeOwned + 'static {
    const KEY: &'static str;

    fn to_path(&self) -> Option<String> {
        None
    }

    fn from_path(_path: &str) -> Option<Self> {
        None
    }
}

/// Sidebar entry metadata attached to a registered screen.
#[derive(Clone)]
pub struct SidebarEntry {
    pub label: String,
    pub icon: IconName,
    pub section: String,
    pub order: i32,
}

type ScreenViewFactory<R> =
    Arc<dyn Fn(R, shell::AccountContext, shell::ShellContext, &mut Window, &mut App) -> AnyView>;

type ErasedViewFactory = Arc<
    dyn Fn(
        serde_json::Value,
        shell::AccountContext,
        shell::ShellContext,
        &mut Window,
        &mut App,
    ) -> Result<AnyView, serde_json::Error>,
>;

type PathMatcher = Arc<dyn Fn(&str) -> Option<serde_json::Value> + Send + Sync>;

/// Registration descriptor for a screen bound to a typed [`Route`].
pub struct Screen<R: Route> {
    title: String,
    sidebar: Option<SidebarEntry>,
    permission: Option<String>,
    scope: Option<String>,
    factory: Option<ScreenViewFactory<R>>,
}

impl<R: Route> Screen<R> {
    pub fn new<V, F>(factory: F) -> Self
    where
        V: Render + 'static,
        F: Fn(R, shell::AccountContext, shell::ShellContext, &mut Window, &mut App) -> Entity<V>
            + 'static,
    {
        Self {
            title: R::KEY.to_string(),
            sidebar: None,
            permission: None,
            scope: None,
            factory: Some(Arc::new(move |route, account, shell, window, cx| {
                factory(route, account, shell, window, cx).into()
            })),
        }
    }

    /// Creates a metadata-only registration stub (used during Phase 0 scaffolding).
    pub fn stub() -> Self {
        Self {
            title: R::KEY.to_string(),
            sidebar: None,
            permission: None,
            scope: None,
            factory: None,
        }
    }

    pub fn title(mut self, title: impl Into<String>) -> Self {
        self.title = title.into();
        self
    }

    pub fn sidebar(mut self, label: impl Into<String>, icon: IconName) -> Self {
        self.sidebar = Some(SidebarEntry {
            label: label.into(),
            icon,
            section: "App".to_string(),
            order: 50,
        });
        self
    }

    pub fn section(mut self, section: impl Into<String>) -> Self {
        if let Some(entry) = self.sidebar.as_mut() {
            entry.section = section.into();
        }
        self
    }

    pub fn order(mut self, order: i32) -> Self {
        if let Some(entry) = self.sidebar.as_mut() {
            entry.order = order;
        }
        self
    }

    pub fn permission(mut self, permission: impl Into<String>) -> Self {
        self.permission = Some(permission.into());
        self
    }

    pub fn scope(mut self, scope: impl Into<String>) -> Self {
        self.scope = Some(scope.into());
        self
    }
}

/// Erased screen registration stored inside [`DesktopApp`].
pub struct RegisteredScreen {
    pub key: &'static str,
    pub title: String,
    pub sidebar: Option<SidebarEntry>,
    pub permission: Option<String>,
    pub scope: Option<String>,
    pub path_matcher: PathMatcher,
    pub factory: Option<ErasedViewFactory>,
}

type CommandHandler =
    Arc<dyn Fn(shell::AccountContext, shell::ShellContext, &mut Window, &mut App)>;

/// Command palette action registered by the starter or product.
pub struct Command {
    pub id: String,
    pub label: String,
    pub shortcut: Option<String>,
    pub permission: Option<String>,
    pub scope: Option<String>,
    pub handler: CommandHandler,
}

impl Command {
    pub fn new<F>(id: impl Into<String>, label: impl Into<String>, handler: F) -> Self
    where
        F: Fn(shell::AccountContext, shell::ShellContext, &mut Window, &mut App) + 'static,
    {
        Self {
            id: id.into(),
            label: label.into(),
            shortcut: None,
            permission: None,
            scope: None,
            handler: Arc::new(handler),
        }
    }

    pub fn shortcut(mut self, shortcut: impl Into<String>) -> Self {
        self.shortcut = Some(shortcut.into());
        self
    }

    pub fn permission(mut self, permission: impl Into<String>) -> Self {
        self.permission = Some(permission.into());
        self
    }

    pub fn scope(mut self, scope: impl Into<String>) -> Self {
        self.scope = Some(scope.into());
        self
    }
}

/// One search result returned by a remote or local [`SearchProvider`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SearchResultItem {
    pub title: String,
    pub subtitle: Option<String>,
    pub route_key: &'static str,
    pub route_params: serde_json::Value,
}

impl SearchResultItem {
    pub fn new<R: Route>(
        title: impl Into<String>,
        subtitle: Option<String>,
        route: &R,
    ) -> Result<Self, serde_json::Error> {
        Ok(Self {
            title: title.into(),
            subtitle,
            route_key: R::KEY,
            route_params: serde_json::to_value(route)?,
        })
    }
}

type SearchFn = Arc<
    dyn Fn(
            String,
            shell::AccountContext,
        ) -> BoxFuture<'static, Result<Vec<SearchResultItem>, ApiError>>
        + Send
        + Sync,
>;

/// Hybrid command palette search provider.
pub struct SearchProvider {
    pub id: String,
    pub label: String,
    pub search: SearchFn,
}

impl SearchProvider {
    pub fn new<F>(id: impl Into<String>, label: impl Into<String>, search: F) -> Self
    where
        F: Fn(
                String,
                shell::AccountContext,
            ) -> BoxFuture<'static, Result<Vec<SearchResultItem>, ApiError>>
            + Send
            + Sync
            + 'static,
    {
        Self {
            id: id.into(),
            label: label.into(),
            search: Arc::new(search),
        }
    }
}

type SettingsSectionFactory = Arc<dyn Fn(shell::AccountContext, &mut Window, &mut App) -> AnyView>;

/// Product-defined section mounted inside the in-window Settings screen.
pub struct SettingsSection {
    pub title: String,
    pub factory: SettingsSectionFactory,
}

type OnboardingCheckFn = Arc<
    dyn Fn(shell::AccountContext) -> BoxFuture<'static, Result<onboarding::Onboarding, ApiError>>
        + Send
        + Sync,
>;

type OnboardingViewFactory = Arc<
    dyn Fn(
        shell::AccountContext,
        &mut Window,
        &mut Context<onboarding::OnboardingHost>,
    ) -> (AnyView, Box<dyn Any>, Option<Subscription>),
>;

pub struct OnboardingRegistration {
    pub check: OnboardingCheckFn,
    pub view: OnboardingViewFactory,
}

/// Top-level desktop application registry configured by `src/user_app.rs`.
pub struct DesktopApp {
    brand: Brand,
    url_scheme: String,
    server_policy: ServerPolicy,
    layout_policy: LayoutPolicy,
    updater_config: Option<updater::UpdaterConfig>,
    home_key: Option<&'static str>,
    screens: BTreeMap<&'static str, RegisteredScreen>,
    disabled_screens: HashSet<&'static str>,
    commands: Vec<Command>,
    search_providers: Vec<SearchProvider>,
    settings_sections: Vec<SettingsSection>,
    onboarding: Option<OnboardingRegistration>,
}

impl Default for DesktopApp {
    fn default() -> Self {
        Self::new()
    }
}

impl DesktopApp {
    pub fn new() -> Self {
        Self {
            brand: Brand::default(),
            url_scheme: "goodbase".to_string(),
            server_policy: ServerPolicy::AskOnLaunch,
            layout_policy: LayoutPolicy::StandardOnly,
            updater_config: None,
            home_key: None,
            screens: BTreeMap::new(),
            disabled_screens: HashSet::new(),
            commands: Vec::new(),
            search_providers: Vec::new(),
            settings_sections: Vec::new(),
            onboarding: None,
        }
    }

    pub fn brand(&mut self, name: impl Into<String>, mark: impl Into<String>) -> &mut Self {
        self.brand = Brand {
            name: name.into(),
            mark: mark.into(),
        };
        self
    }

    pub fn url_scheme(&mut self, scheme: impl Into<String>) -> &mut Self {
        self.url_scheme = scheme.into();
        self
    }

    pub fn server(&mut self, policy: ServerPolicy) -> &mut Self {
        self.server_policy = policy;
        self
    }

    pub fn layouts(&mut self, policy: LayoutPolicy) -> &mut Self {
        self.layout_policy = policy;
        self
    }

    pub fn updater(&mut self, config: Option<updater::UpdaterConfig>) -> &mut Self {
        self.updater_config = config;
        self
    }

    pub fn home<R: Route>(&mut self) -> &mut Self {
        self.home_key = Some(R::KEY);
        self
    }

    pub fn screen<R: Route>(&mut self, screen: Screen<R>) -> &mut Self {
        let factory = screen.factory.map(|f| -> ErasedViewFactory {
            Arc::new(move |params, account, shell, window, cx| {
                let route: R = serde_json::from_value(params)?;
                Ok(f(route, account, shell, window, cx))
            })
        });
        let path_matcher: PathMatcher =
            Arc::new(|path| R::from_path(path).and_then(|route| serde_json::to_value(route).ok()));
        self.disabled_screens.remove(R::KEY);
        self.screens.insert(
            R::KEY,
            RegisteredScreen {
                key: R::KEY,
                title: screen.title,
                sidebar: screen.sidebar,
                permission: screen.permission,
                scope: screen.scope,
                path_matcher,
                factory,
            },
        );
        self
    }

    pub fn disable_screen<R: Route>(&mut self) -> &mut Self {
        self.screens.remove(R::KEY);
        self.disabled_screens.insert(R::KEY);
        self
    }

    pub fn command(&mut self, command: Command) -> &mut Self {
        self.commands.push(command);
        self
    }

    pub fn search_provider(&mut self, provider: SearchProvider) -> &mut Self {
        self.search_providers.push(provider);
        self
    }

    pub fn settings_section<V, F>(&mut self, title: impl Into<String>, factory: F) -> &mut Self
    where
        V: Render + 'static,
        F: Fn(shell::AccountContext, &mut Window, &mut App) -> Entity<V> + 'static,
    {
        self.settings_sections.push(SettingsSection {
            title: title.into(),
            factory: Arc::new(move |account, window, cx| factory(account, window, cx).into()),
        });
        self
    }

    pub fn onboarding<V, C, F>(&mut self, check: C, view: F) -> &mut Self
    where
        V: Render + EventEmitter<onboarding::OnboardingEvent> + 'static,
        C: Fn(
                shell::AccountContext,
            ) -> BoxFuture<'static, Result<onboarding::Onboarding, ApiError>>
            + Send
            + Sync
            + 'static,
        F: Fn(shell::AccountContext, &mut Window, &mut Context<V>) -> V + 'static,
    {
        let view_fn = Arc::new(view);
        self.onboarding = Some(OnboardingRegistration {
            check: Arc::new(check),
            view: Arc::new(move |account, window, cx| {
                let f = Arc::clone(&view_fn);
                let entity = cx.new(|cx| f(account, window, cx));
                let subscription = cx.subscribe_in(
                    &entity,
                    window,
                    |host, _emitter, event, window, cx| match event {
                        onboarding::OnboardingEvent::Recheck => host.recheck(window, cx),
                    },
                );
                (entity.clone().into(), Box::new(entity), Some(subscription))
            }),
        });
        self
    }

    pub fn brand_config(&self) -> &Brand {
        &self.brand
    }

    pub fn url_scheme_name(&self) -> &str {
        &self.url_scheme
    }

    pub fn server_policy(&self) -> &ServerPolicy {
        &self.server_policy
    }

    pub fn layout_policy(&self) -> LayoutPolicy {
        self.layout_policy
    }

    pub fn updater_config(&self) -> Option<&updater::UpdaterConfig> {
        self.updater_config.as_ref()
    }

    pub fn home_key(&self) -> Option<&'static str> {
        self.home_key
    }

    pub fn has_screen(&self, key: &str) -> bool {
        self.screens.contains_key(key)
    }

    pub fn screens(&self) -> &BTreeMap<&'static str, RegisteredScreen> {
        &self.screens
    }

    pub fn commands(&self) -> &[Command] {
        &self.commands
    }

    pub fn search_providers(&self) -> &[SearchProvider] {
        &self.search_providers
    }

    pub fn settings_sections(&self) -> &[SettingsSection] {
        &self.settings_sections
    }

    pub fn onboarding_registration(&self) -> Option<&OnboardingRegistration> {
        self.onboarding.as_ref()
    }
}
