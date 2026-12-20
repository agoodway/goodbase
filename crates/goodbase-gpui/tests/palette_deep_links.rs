extern crate gpui_kit as gpui;

use std::cell::RefCell;
use std::rc::Rc;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use goodbase_client::ApiError;
use goodbase_gpui::deep_links::{
    DeepLink, DeepLinkError, PendingDeepLinkQueue, parse_deep_link, parse_web_notification_path,
    resolve_deep_link,
};
use goodbase_gpui::palette::{
    CommandPaletteEvent, CommandPaletteView, DEFAULT_MIN_SEARCH_LENGTH, DEFAULT_SEARCH_DEBOUNCE,
    HybridSearchCoordinator, OpenBehavior, PaletteController, PaletteItemKind,
    ProviderSearchUpdate, fuzzy_score,
};
use goodbase_gpui::prelude::*;
use goodbase_gpui::shell::ShellAction;
use goodbase_gpui::testing::TestDesktop;
use goodbase_gpui::ui::{ThemePreference, apply_theme};
use gpui_kit::component::{IconName, Root};
use gpui_kit::{AppContext as _, Entity, TestAppContext};
use serde::{Deserialize, Serialize};
use serde_json::json;
use tokio::sync::oneshot;

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
struct OverviewRoute;

impl Route for OverviewRoute {
    const KEY: &'static str = "test.overview";

    fn to_path(&self) -> Option<String> {
        Some("/".to_string())
    }

    fn from_path(path: &str) -> Option<Self> {
        matches!(path, "" | "/").then_some(Self)
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
struct FilesRoute;

impl Route for FilesRoute {
    const KEY: &'static str = "test.files";

    fn to_path(&self) -> Option<String> {
        Some("/files".to_string())
    }

    fn from_path(path: &str) -> Option<Self> {
        (path == "/files").then_some(Self)
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
struct ProjectDetailRoute {
    id: String,
}

impl Route for ProjectDetailRoute {
    const KEY: &'static str = "test.project_detail";

    fn to_path(&self) -> Option<String> {
        Some(format!("/projects/{}", self.id))
    }

    fn from_path(path: &str) -> Option<Self> {
        let rest = path.strip_prefix("/projects/")?;
        if rest.is_empty() || rest.contains('/') {
            return None;
        }
        Some(Self {
            id: rest.to_string(),
        })
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
struct AdminRoute;

impl Route for AdminRoute {
    const KEY: &'static str = "test.admin";

    fn to_path(&self) -> Option<String> {
        Some("/admin".to_string())
    }

    fn from_path(path: &str) -> Option<Self> {
        (path == "/admin").then_some(Self)
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
struct SettingsRoute;

impl Route for SettingsRoute {
    const KEY: &'static str = "test.settings";

    fn to_path(&self) -> Option<String> {
        Some("/settings".to_string())
    }

    fn from_path(path: &str) -> Option<Self> {
        (path == "/settings").then_some(Self)
    }
}

fn sample_app() -> DesktopApp {
    let mut app = DesktopApp::new();
    app.brand("Acme Desktop", "AD")
        .url_scheme("goodbase")
        .home::<OverviewRoute>()
        .screen(
            Screen::<OverviewRoute>::stub()
                .title("Overview")
                .sidebar("Overview", IconName::LayoutDashboard)
                .section("Workspace")
                .order(0),
        )
        .screen(
            Screen::<FilesRoute>::stub()
                .title("Files")
                .sidebar("Files", IconName::Folder)
                .section("Workspace")
                .order(10)
                .permission("files:view")
                .scope("api:read"),
        )
        .screen(
            Screen::<ProjectDetailRoute>::stub()
                .title("Project Detail")
                .permission("projects:view")
                .scope("api:read"),
        )
        .screen(
            Screen::<AdminRoute>::stub()
                .title("Admin")
                .sidebar("Admin", IconName::Settings2)
                .section("Operations")
                .order(20)
                .permission("admin:access")
                .scope("api:admin"),
        )
        .screen(
            Screen::<SettingsRoute>::stub()
                .title("Settings")
                .sidebar("Settings", IconName::Settings)
                .section("Workspace")
                .order(90),
        )
        .command(Command::new("new-note", "New Note", |_, _, _, _| {}).shortcut("Cmd+N"))
        .command(
            Command::new("upload-file", "Upload File", |_, _, _, _| {})
                .shortcut("Cmd+U")
                .permission("files:write")
                .scope("api:write"),
        )
        .command(
            Command::new("audit-export", "Export Audit Log", |_, _, _, _| {})
                .permission("admin:access"),
        );
    app
}

#[test]
fn palette_controller_filters_screens_and_commands_by_permission_and_scope() {
    let harness = TestDesktop::new(sample_app());

    let (viewer, _) = harness.account_context("acme", ["files:view".into()], ["api:read".into()]);
    let controller = PaletteController::new(harness.app(), &viewer);
    let titles: Vec<&str> = controller
        .items()
        .iter()
        .map(|item| item.title.as_str())
        .collect();
    assert_eq!(
        titles,
        vec![
            "Go to Overview",
            "Go to Files",
            "Go to Settings",
            "New Note",
        ]
    );

    let (missing_scope, _) = harness.account_context(
        "acme",
        ["files:view".into(), "files:write".into()],
        ["api:read".into()],
    );
    let missing_scope_controller = PaletteController::new(harness.app(), &missing_scope);
    assert!(
        !missing_scope_controller
            .items()
            .iter()
            .any(|item| item.id == "command:upload-file")
    );

    let (missing_perm, _) = harness.account_context("acme", [], ["api:read".into()]);
    let missing_perm_controller = PaletteController::new(harness.app(), &missing_perm);
    assert!(
        !missing_perm_controller
            .items()
            .iter()
            .any(|item| item.id == "screen:test.files")
    );

    let (admin, _) = harness.account_context(
        "acme",
        [
            "files:view".into(),
            "files:write".into(),
            "admin:access".into(),
        ],
        ["api:read".into(), "api:write".into(), "api:admin".into()],
    );
    let admin_controller = PaletteController::new(harness.app(), &admin);
    let admin_titles: Vec<&str> = admin_controller
        .items()
        .iter()
        .map(|item| item.title.as_str())
        .collect();
    assert_eq!(
        admin_titles,
        vec![
            "Go to Overview",
            "Go to Files",
            "Go to Admin",
            "Go to Settings",
            "New Note",
            "Upload File",
            "Export Audit Log",
        ]
    );
}

#[test]
fn palette_local_filtering_keyboard_navigation_and_open_behavior() {
    assert!(
        fuzzy_score("files", "Go to Files").unwrap() > fuzzy_score("gfs", "Go to Files").unwrap()
    );
    assert!(fuzzy_score("xyz", "Go to Files").is_none());

    let harness = TestDesktop::new(sample_app());
    let (account, _) = harness.account_context(
        "acme",
        ["files:view".into(), "files:write".into()],
        ["api:read".into(), "api:write".into()],
    );
    let mut controller = PaletteController::new(harness.app(), &account);
    assert_eq!(controller.selected_index(), 0);

    let total = controller.items().len();
    controller.move_prev();
    assert_eq!(controller.selected_index(), total - 1);

    controller.move_next();
    assert_eq!(controller.selected_index(), 0);
    controller.move_next();
    assert_eq!(controller.selected_index(), 1);
    assert_eq!(
        controller.selected_item().map(|item| item.title.as_str()),
        Some("Go to Files")
    );

    let preview = controller
        .activate(OpenBehavior::Preview)
        .expect("selected item activates as preview");
    assert_eq!(preview.open_behavior, OpenBehavior::Preview);
    assert!(!preview.is_kept());
    assert_eq!(
        preview.to_shell_action(),
        Some(ShellAction::Open {
            key: FilesRoute::KEY,
            params: serde_json::Value::Null,
            kept: false,
        })
    );

    let kept = controller
        .activate(OpenBehavior::Kept)
        .expect("selected item activates as kept");
    assert_eq!(kept.open_behavior, OpenBehavior::Kept);
    assert!(kept.is_kept());
    assert_eq!(
        kept.to_shell_action(),
        Some(ShellAction::Open {
            key: FilesRoute::KEY,
            params: serde_json::Value::Null,
            kept: true,
        })
    );

    let _ = controller.set_query("UPL");
    assert_eq!(controller.selected_index(), 0);
    assert_eq!(
        controller.selected_item().map(|item| item.title.as_str()),
        Some("Upload File")
    );
    let cmd_activation = controller
        .activate(OpenBehavior::Preview)
        .expect("command activates");
    assert_eq!(
        cmd_activation.item.kind,
        PaletteItemKind::ExecuteCommand {
            id: "upload-file".to_string(),
        }
    );
    assert_eq!(cmd_activation.to_shell_action(), None);
}

#[tokio::test]
async fn hybrid_search_discards_stale_generation_and_isolates_provider_errors() {
    let default_coord = HybridSearchCoordinator::new();
    assert_eq!(default_coord.debounce(), DEFAULT_SEARCH_DEBOUNCE);
    assert_eq!(default_coord.min_search_length(), DEFAULT_MIN_SEARCH_LENGTH);

    let slow_gate = Arc::new(Mutex::new(None::<oneshot::Receiver<()>>));
    let (release_slow_tx, release_slow_rx) = oneshot::channel::<()>();
    *slow_gate.lock().expect("slow gate lock") = Some(release_slow_rx);
    let slow_gate_provider = Arc::clone(&slow_gate);

    let mut app = sample_app();
    app.search_provider(SearchProvider::new(
        "projects",
        "Projects",
        move |query, _| {
            let slow_gate = Arc::clone(&slow_gate_provider);
            Box::pin(async move {
                if query == "old" {
                    let rx = slow_gate.lock().expect("slow gate lock").take();
                    if let Some(rx) = rx {
                        let _ = rx.await;
                    }
                    return Ok(vec![
                        SearchResultItem::new(
                            "Stale Old Project",
                            Some("Should be dropped".to_string()),
                            &ProjectDetailRoute {
                                id: "stale-1".to_string(),
                            },
                        )
                        .expect("serialize route"),
                    ]);
                }

                Ok(vec![
                    SearchResultItem::new(
                        "New Project 99",
                        Some("Fresh remote hit".to_string()),
                        &ProjectDetailRoute {
                            id: "99".to_string(),
                        },
                    )
                    .expect("serialize route"),
                ])
            })
        },
    ))
    .search_provider(SearchProvider::new("broken", "External", |_query, _| {
        Box::pin(async move { Err(ApiError::Transport("provider offline".to_string())) })
    }));

    let harness = TestDesktop::new(app);
    let (account, _) = harness.account_context(
        "acme",
        ["files:view".into(), "projects:view".into()],
        ["api:read".into()],
    );

    let mut controller = PaletteController::with_coordinator(
        harness.app(),
        &account,
        HybridSearchCoordinator::with_config(Duration::from_millis(5), 2),
    );

    let short = controller.set_query("n");
    assert!(!short.should_search_remote);
    assert!(!controller.is_searching());

    let dispatch_old = controller.set_query("old");
    assert!(dispatch_old.should_search_remote);
    let gen_old = dispatch_old.generation;
    let projects_provider = controller.providers()[0].clone();
    let slow_account = account.clone();
    let slow_task = tokio::spawn(async move {
        let result = projects_provider
            .search("old".to_string(), slow_account)
            .await;
        ProviderSearchUpdate {
            generation: gen_old,
            provider_index: 0,
            provider_id: projects_provider.id,
            provider_label: projects_provider.label,
            result,
        }
    });

    let (dispatch_new, mut rx) = controller.schedule_remote_search("new", account.clone());
    assert!(dispatch_new.generation > gen_old);
    assert!(dispatch_new.should_search_remote);
    assert!(controller.is_searching());

    while let Some(update) = rx.recv().await {
        assert!(controller.apply_remote_update(update));
    }
    assert!(!controller.is_searching());

    let titles: Vec<&str> = controller
        .items()
        .iter()
        .map(|item| item.title.as_str())
        .collect();
    assert_eq!(titles, vec!["New Note", "New Project 99"]);
    assert_eq!(controller.provider_errors().len(), 1);
    assert_eq!(controller.provider_errors()[0].provider_id, "broken");

    let _ = release_slow_tx.send(());
    let stale_update = slow_task.await.expect("slow task finished");
    assert!(!controller.apply_remote_update(stale_update));

    let titles_after_stale: Vec<&str> = controller
        .items()
        .iter()
        .map(|item| item.title.as_str())
        .collect();
    assert_eq!(titles_after_stale, vec!["New Note", "New Project 99"]);
}

#[test]
fn hybrid_search_schedule_runs_without_caller_tokio_runtime() {
    let mut app = sample_app();
    app.search_provider(SearchProvider::new("files", "Files", |query, _| {
        Box::pin(async move {
            Ok(vec![
                SearchResultItem::new(format!("Remote: {query}"), None, &FilesRoute)
                    .expect("serialize route"),
            ])
        })
    }));

    let harness = TestDesktop::new(app);
    let (account, _) = harness.account_context("acme", ["files:view".into()], ["api:read".into()]);

    let mut controller = PaletteController::with_coordinator(
        harness.app(),
        &account,
        HybridSearchCoordinator::with_config(Duration::from_millis(5), 2),
    );

    let (dispatch, mut rx) = controller.schedule_remote_search("spec", account);
    assert!(dispatch.should_search_remote);
    let update = rx
        .blocking_recv()
        .expect("remote search resolves via shared Tokio runtime");
    assert!(controller.apply_remote_update(update));
    assert!(!controller.is_searching());
    assert!(
        controller
            .items()
            .iter()
            .any(|item| item.title == "Remote: spec")
    );
}

#[tokio::test]
async fn hybrid_search_debounce_aborts_superseded_tasks_before_execution() {
    let calls = Arc::new(AtomicUsize::new(0));
    let calls_provider = Arc::clone(&calls);

    let mut app = sample_app();
    app.search_provider(SearchProvider::new("files", "Files", move |query, _| {
        let calls = Arc::clone(&calls_provider);
        Box::pin(async move {
            calls.fetch_add(1, Ordering::SeqCst);
            Ok(vec![
                SearchResultItem::new(format!("Match: {query}"), None, &FilesRoute)
                    .expect("serialize route"),
            ])
        })
    }));

    let harness = TestDesktop::new(app);
    let (account, _) = harness.account_context("acme", ["files:view".into()], ["api:read".into()]);

    let mut controller = PaletteController::with_coordinator(
        harness.app(),
        &account,
        HybridSearchCoordinator::with_config(Duration::from_millis(40), 2),
    );

    let (_d1, mut rx1) = controller.schedule_remote_search("alpha", account.clone());
    let (_d2, mut rx2) = controller.schedule_remote_search("beta", account);

    assert!(rx1.recv().await.is_none());

    let update = rx2
        .recv()
        .await
        .expect("second debounced query delivers result");
    assert!(controller.apply_remote_update(update));
    assert_eq!(calls.load(Ordering::SeqCst), 1);
    assert!(
        controller
            .items()
            .iter()
            .any(|item| item.title == "Match: beta")
    );
}

#[test]
fn deep_link_parsing_validation_and_web_notification_paths() {
    let valid = parse_deep_link("goodbase://acme/projects/42", "goodbase").expect("valid link");
    assert_eq!(
        valid,
        DeepLink {
            scheme: "goodbase".to_string(),
            account_slug: "acme".to_string(),
            path: "/projects/42".to_string(),
        }
    );

    let upper_scheme = parse_deep_link("GOODBASE://acme-corp-2/files/?sort=name", "goodbase")
        .expect("case-insensitive scheme");
    assert_eq!(upper_scheme.scheme, "goodbase");
    assert_eq!(upper_scheme.account_slug, "acme-corp-2");
    assert_eq!(upper_scheme.path, "/files?sort=name");

    assert_eq!(
        parse_deep_link("goodbase://acme", "goodbase")
            .expect("bare root")
            .path,
        "/"
    );
    assert_eq!(
        parse_deep_link("goodbase://acme/", "goodbase")
            .expect("trailing slash root")
            .path,
        "/"
    );

    assert_eq!(
        parse_deep_link("otherapp://acme/files", "goodbase"),
        Err(DeepLinkError::SchemeMismatch)
    );

    assert_eq!(
        parse_deep_link("goodbase:///files", "goodbase"),
        Err(DeepLinkError::MissingAccount)
    );
    assert_eq!(
        parse_deep_link("goodbase://", "goodbase"),
        Err(DeepLinkError::MissingAccount)
    );

    for bad in [
        "goodbase://BadSlug/files",
        "goodbase://acme--corp/files",
        "goodbase://-acme/files",
        "goodbase://acme-/files",
        "goodbase://acme_corp/files",
        "goodbase://acme.example/files",
    ] {
        assert_eq!(
            parse_deep_link(bad, "goodbase"),
            Err(DeepLinkError::InvalidAccountSlug),
            "expected InvalidAccountSlug for {bad}"
        );
    }

    for malformed in [
        "",
        "not-a-url",
        "goodbase:acme/files",
        "goodbase://user@acme/files",
        "goodbase://acme:8080/files",
        " goodbase://acme/files",
    ] {
        assert_eq!(
            parse_deep_link(malformed, "goodbase"),
            Err(DeepLinkError::InvalidUrl),
            "expected InvalidUrl for {malformed}"
        );
    }

    assert_eq!(
        parse_web_notification_path("https://app.acme.com/dashboard/accounts/acme/projects/42"),
        Some(("acme".to_string(), "/projects/42".to_string()))
    );
    assert_eq!(
        parse_web_notification_path(
            "https://app.acme.com/dashboard/accounts/acme/projects/42/?tab=runs#top"
        ),
        Some(("acme".to_string(), "/projects/42?tab=runs".to_string()))
    );
    assert_eq!(
        parse_web_notification_path("/accounts/acme/files"),
        Some(("acme".to_string(), "/files".to_string()))
    );
    assert_eq!(
        parse_web_notification_path("/dashboard/accounts/acme-2/"),
        Some(("acme-2".to_string(), "/".to_string()))
    );
    assert_eq!(
        DeepLink::from_web_notification_path("GoodBase", "/accounts/acme/files"),
        Some(DeepLink {
            scheme: "goodbase".to_string(),
            account_slug: "acme".to_string(),
            path: "/files".to_string(),
        })
    );

    for rejected in [
        "",
        "/settings",
        "/accounts/",
        "/accounts/BadSlug/files",
        "//evil.example/accounts/acme/files",
        "javascript:alert(1)",
        "ftp://app.acme.com/accounts/acme/files",
        "/accounts/acme/../../etc/passwd",
    ] {
        assert_eq!(
            parse_web_notification_path(rejected),
            None,
            "expected None for {rejected}"
        );
    }
}

#[test]
fn deep_link_resolution_enforces_permissions_and_always_opens_as_kept() {
    let harness = TestDesktop::new(sample_app());

    let project_link = parse_deep_link("goodbase://acme/projects/42", "goodbase").unwrap();
    let files_query_link = parse_deep_link("goodbase://acme/files?sort=name", "goodbase").unwrap();
    let unknown_link = parse_deep_link("goodbase://acme/unknown/page", "goodbase").unwrap();

    let (no_perm, _) = harness.account_context("acme", [], ["api:read".into()]);
    assert_eq!(
        resolve_deep_link(&project_link, harness.app(), &no_perm),
        Err(DeepLinkError::AccessDenied)
    );

    let (no_scope, _) = harness.account_context("acme", ["projects:view".into()], []);
    assert_eq!(
        resolve_deep_link(&project_link, harness.app(), &no_scope),
        Err(DeepLinkError::AccessDenied)
    );

    let (authorized, _) = harness.account_context(
        "acme",
        ["files:view".into(), "projects:view".into()],
        ["api:read".into()],
    );
    let resolved = resolve_deep_link(&project_link, harness.app(), &authorized)
        .expect("authorized project deep link resolves");
    assert_eq!(resolved.account_slug, "acme");
    assert_eq!(resolved.route_key, ProjectDetailRoute::KEY);
    assert_eq!(resolved.params, json!({ "id": "42" }));
    assert_eq!(resolved.open_behavior, OpenBehavior::Kept);
    assert_eq!(
        resolved.to_shell_action(),
        ShellAction::Open {
            key: ProjectDetailRoute::KEY,
            params: json!({ "id": "42" }),
            kept: true,
        }
    );

    let resolved_files = resolve_deep_link(&files_query_link, harness.app(), &authorized)
        .expect("files link with query resolves");
    assert_eq!(resolved_files.route_key, FilesRoute::KEY);
    assert_eq!(resolved_files.open_behavior, OpenBehavior::Kept);

    assert_eq!(
        resolve_deep_link(&unknown_link, harness.app(), &authorized),
        Err(DeepLinkError::UnmatchedRoute)
    );
}

#[test]
fn deep_link_resolution_rejects_mismatched_account_slug_before_route_matching() {
    let harness = TestDesktop::new(sample_app());
    let (acme_authorized, _) = harness.account_context(
        "acme",
        ["files:view".into(), "projects:view".into()],
        ["api:read".into()],
    );

    let northwind_project =
        parse_deep_link("goodbase://northwind/projects/42", "goodbase").unwrap();
    assert_eq!(
        resolve_deep_link(&northwind_project, harness.app(), &acme_authorized),
        Err(DeepLinkError::AccessDenied)
    );

    let northwind_unknown =
        parse_deep_link("goodbase://northwind/unknown/page", "goodbase").unwrap();
    assert_eq!(
        resolve_deep_link(&northwind_unknown, harness.app(), &acme_authorized),
        Err(DeepLinkError::AccessDenied)
    );
}

#[test]
fn pending_deep_link_queue_latest_wins_and_preempts_session_restoration() {
    let queue = PendingDeepLinkQueue::new();
    let shared_clone = queue.clone();
    assert!(!queue.has_pending());
    assert_eq!(queue.take_pending(), None);

    let first = queue
        .enqueue_raw("goodbase://acme/files", "goodbase")
        .expect("first deep link queued");
    assert_eq!(first.path, "/files");
    assert!(shared_clone.has_pending());

    assert_eq!(
        queue.enqueue_raw("other://acme/settings", "goodbase"),
        Err(DeepLinkError::SchemeMismatch)
    );
    assert_eq!(queue.peek(), Some(first));

    let second = queue
        .enqueue_raw("goodbase://acme/projects/42", "goodbase")
        .expect("second deep link queued");
    assert_eq!(shared_clone.peek(), Some(second.clone()));

    let restored_fallback = DeepLink {
        scheme: "goodbase".to_string(),
        account_slug: "acme".to_string(),
        path: "/".to_string(),
    };
    let startup_target = shared_clone.take_pending().unwrap_or(restored_fallback);
    assert_eq!(startup_target, second);
    assert!(!queue.has_pending());
    assert_eq!(queue.take_pending(), None);
}

#[gpui_kit::test]
fn command_palette_view_draws_cleanly_inside_root(cx: &mut TestAppContext) {
    cx.update(|cx| {
        gpui_kit::init(cx);
        apply_theme(ThemePreference::Dark, None, cx);
    });

    let mut app = sample_app();
    app.search_provider(SearchProvider::new("projects", "Projects", |_query, _| {
        Box::pin(async move { Ok(Vec::new()) })
    }));
    let harness = TestDesktop::new(app);
    let (account, _) = harness.account_context(
        "acme",
        ["files:view".into(), "files:write".into()],
        ["api:read".into(), "api:write".into()],
    );

    let mut controller = PaletteController::new(harness.app(), &account);
    let dispatch = controller.set_query("fi");
    let _ = controller.accept_remote_results(
        dispatch.generation,
        "projects",
        "Projects",
        Ok(vec![
            SearchResultItem::new(
                "Finance Workspace",
                Some("Project #7".to_string()),
                &ProjectDetailRoute {
                    id: "7".to_string(),
                },
            )
            .expect("serialize route"),
        ]),
    );
    let _ = controller.accept_remote_results(
        dispatch.generation,
        "broken",
        "External",
        Err(ApiError::Transport("timeout".to_string())),
    );

    let view_slot: Rc<RefCell<Option<Entity<CommandPaletteView>>>> = Rc::new(RefCell::new(None));
    let slot_clone = Rc::clone(&view_slot);
    let (_root, cx) = cx.add_window_view(move |window, cx| {
        let view = cx.new(|cx| CommandPaletteView::new(controller, cx));
        *slot_clone.borrow_mut() = Some(view.clone());
        Root::new(view, window, cx)
    });

    let palette_view = view_slot.borrow().clone().expect("palette view mounted");
    let events: Arc<Mutex<Vec<CommandPaletteEvent>>> = Arc::new(Mutex::new(Vec::new()));
    let events_sink = Arc::clone(&events);

    let _sub = cx.update(|_window, cx| {
        cx.subscribe(&palette_view, move |_, event: &CommandPaletteEvent, _| {
            events_sink.lock().expect("events lock").push(event.clone());
        })
    });

    cx.update(|window, cx| window.draw(cx).clear(cx));

    cx.update(|window, cx| {
        apply_theme(ThemePreference::Light, Some(window), cx);
        palette_view.update(cx, |view, cx| {
            view.move_next(cx);
            let _ = view.activate(OpenBehavior::Preview, cx);
            let _ = view.activate(OpenBehavior::Kept, cx);
            let _ = view.set_query("zzzz-no-matches", cx);
            assert!(!view.controller().is_searching());
            view.dismiss(cx);
        });
        window.draw(cx).clear(cx);
    });

    let recorded = events.lock().expect("events lock").clone();
    assert_eq!(recorded.len(), 3);
    assert!(matches!(
        &recorded[0],
        CommandPaletteEvent::Activated(act) if act.open_behavior == OpenBehavior::Preview
    ));
    assert!(matches!(
        &recorded[1],
        CommandPaletteEvent::Activated(act) if act.open_behavior == OpenBehavior::Kept
    ));
    assert_eq!(recorded[2], CommandPaletteEvent::Dismissed);
}
