use std::sync::Arc;

use goodbase_client::{Account, Credential, Me, Notification, NotificationSubject, User};
use goodbase_gpui::notifications_os::{
    AccountAccess, DeliveryOutcome, DesktopNotificationPrefs, DesktopOsNotificationBridge,
    MockOsNotificationBridge, NotificationCenter, NotificationClickTarget, NotificationPermission,
    OsNotificationBridge, OsNotificationRequest, SubjectResolver, format_account_banner_title,
    resolve_notification_click,
};
use goodbase_gpui::realtime::NotificationPushEvent;
use goodbase_gpui::{DesktopApp, Route, Screen};
use serde::{Deserialize, Serialize};
use serde_json::json;

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
struct OverviewRoute;

impl Route for OverviewRoute {
    const KEY: &'static str = "base.overview";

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
    const KEY: &'static str = "base.files";

    fn to_path(&self) -> Option<String> {
        Some("/files".to_string())
    }

    fn from_path(path: &str) -> Option<Self> {
        (path == "/files").then_some(Self)
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
struct IssueRoute {
    id: String,
}

impl Route for IssueRoute {
    const KEY: &'static str = "app.issue";

    fn to_path(&self) -> Option<String> {
        Some(format!("/issues/{}", self.id))
    }

    fn from_path(path: &str) -> Option<Self> {
        let id = path.strip_prefix("/issues/")?;
        if id.is_empty() || id.contains('/') {
            return None;
        }
        Some(Self { id: id.to_string() })
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
struct BillingRoute;

impl Route for BillingRoute {
    const KEY: &'static str = "app.billing";

    fn to_path(&self) -> Option<String> {
        Some("/billing".to_string())
    }

    fn from_path(path: &str) -> Option<Self> {
        (path == "/billing").then_some(Self)
    }
}

fn sample_notification(
    id: &str,
    title: &str,
    body: Option<&str>,
    path: Option<&str>,
    subject: Option<NotificationSubject>,
) -> Notification {
    Notification {
        id: id.to_string(),
        kind: "activity.alert".to_string(),
        kind_label: "Alert".to_string(),
        title: title.to_string(),
        body: body.map(ToString::to_string),
        path: path.map(ToString::to_string),
        subject,
        read_at: None,
        inserted_at: "2026-12-15T12:00:00Z".to_string(),
    }
}

fn test_desktop_app() -> DesktopApp {
    let mut app = DesktopApp::new();
    app.home::<OverviewRoute>()
        .screen(Screen::<OverviewRoute>::stub().title("Overview"))
        .screen(
            Screen::<FilesRoute>::stub()
                .title("Files")
                .permission("files:view")
                .scope("api:read"),
        )
        .screen(
            Screen::<IssueRoute>::stub()
                .title("Issue")
                .permission("issues:view")
                .scope("api:read"),
        )
        .screen(
            Screen::<BillingRoute>::stub()
                .title("Billing")
                .permission("billing:view")
                .scope("api:read"),
        );
    app
}

#[test]
fn never_requests_os_permission_automatically_before_opt_in() {
    let bridge = Arc::new(MockOsNotificationBridge::new());
    let mut center = NotificationCenter::new(Arc::clone(&bridge));

    assert_eq!(
        center.prefs(),
        DesktopNotificationPrefs {
            enabled: false,
            mute_when_focused: true,
        }
    );
    assert_eq!(bridge.permission(), NotificationPermission::NotDetermined);
    assert_eq!(bridge.permission_requested_count(), 0);

    let notification = sample_notification(
        "ntf_1",
        "New deploy ready",
        Some("Release v2.4 finished"),
        Some("/files"),
        None,
    );

    let outcome = center.handle_incoming_notification(&notification, "acme", "Acme Studio", None);
    assert_eq!(outcome, DeliveryOutcome::SuppressedDisabled);
    assert_eq!(bridge.permission_requested_count(), 0);
    assert!(bridge.sent_notifications().is_empty());

    // Even if local prefs were previously enabled while OS permission is still
    // NotDetermined or Denied, incoming notifications must not trigger an OS prompt.
    center.set_prefs(DesktopNotificationPrefs {
        enabled: true,
        mute_when_focused: true,
    });
    let outcome = center.handle_incoming_notification(&notification, "acme", "Acme Studio", None);
    assert_eq!(outcome, DeliveryOutcome::SuppressedPermission);
    assert_eq!(bridge.permission_requested_count(), 0);
    assert!(bridge.sent_notifications().is_empty());

    bridge.set_permission(NotificationPermission::Denied);
    let outcome = center.handle_incoming_notification(&notification, "acme", "Acme Studio", None);
    assert_eq!(outcome, DeliveryOutcome::SuppressedPermission);
    assert_eq!(bridge.permission_requested_count(), 0);
    assert!(bridge.sent_notifications().is_empty());
}

#[test]
fn explicit_opt_in_requests_permission_once_and_enables_delivery_when_granted() {
    let bridge = Arc::new(MockOsNotificationBridge::new());
    let mut center = NotificationCenter::new(Arc::clone(&bridge));

    let permission = center.opt_in_desktop_alerts();
    assert_eq!(permission, NotificationPermission::Granted);
    assert_eq!(bridge.permission_requested_count(), 1);
    assert!(center.prefs().enabled);

    let notification = sample_notification(
        "ntf_2",
        "Invoice paid",
        Some("Acme Studio paid $490"),
        Some("/billing"),
        None,
    );
    let outcome = center.handle_incoming_notification(&notification, "acme", "Acme Studio", None);
    assert_eq!(outcome, DeliveryOutcome::Delivered);
    assert_eq!(bridge.permission_requested_count(), 1);

    let sent = bridge.sent_notifications();
    assert_eq!(sent.len(), 1);
    assert_eq!(sent[0].notification_id, "ntf_2");
    assert_eq!(sent[0].account_slug, "acme");
    assert_eq!(sent[0].account_name, "Acme Studio");
    assert_eq!(sent[0].title, "Acme Studio: Invoice paid");
    assert_eq!(sent[0].formatted_title(), "Acme Studio: Invoice paid");
    assert_eq!(sent[0].body.as_deref(), Some("Acme Studio paid $490"));
    assert_eq!(sent[0].path.as_deref(), Some("/billing"));
}

#[test]
fn explicit_opt_in_stays_disabled_when_os_denies_permission() {
    let bridge = Arc::new(MockOsNotificationBridge::new());
    bridge.set_request_permission_result(NotificationPermission::Denied);
    let mut center = NotificationCenter::new(Arc::clone(&bridge));

    let permission = center.opt_in_desktop_alerts();
    assert_eq!(permission, NotificationPermission::Denied);
    assert_eq!(bridge.permission_requested_count(), 1);
    assert!(!center.prefs().enabled);

    let notification = sample_notification("ntf_3", "Comment added", None, None, None);
    let outcome = center.handle_incoming_notification(&notification, "acme", "Acme Studio", None);
    assert_eq!(outcome, DeliveryOutcome::SuppressedDisabled);
    assert!(bridge.sent_notifications().is_empty());
}

#[test]
fn focus_suppression_mutes_focused_account_while_delivering_background_account_banners() {
    let bridge = Arc::new(MockOsNotificationBridge::new());
    let mut center = NotificationCenter::new(Arc::clone(&bridge));
    assert_eq!(
        center.opt_in_desktop_alerts(),
        NotificationPermission::Granted
    );

    // Track unread counts alongside banner delivery.
    center.handle_push_event(&NotificationPushEvent::NewNotification {
        account_slug: "acme".to_string(),
        id: "ntf_acme".to_string(),
        unread_count: 1,
    });
    let acme_notification = sample_notification(
        "ntf_acme",
        "New comment on #12",
        Some("Looks ready to merge"),
        Some("/issues/12"),
        None,
    );
    let acme_outcome = center.handle_incoming_notification(
        &acme_notification,
        "acme",
        "Acme Studio",
        Some("acme"),
    );
    assert_eq!(acme_outcome, DeliveryOutcome::SuppressedFocused);
    assert!(bridge.sent_notifications().is_empty());
    // Unread badge still reflects the focused account's new notification.
    assert_eq!(center.total_unread(), 1);
    assert_eq!(bridge.last_badge_count(), Some(1));

    // Another accessible background account posts an unmistakable account-prefixed banner.
    center.handle_push_event(&NotificationPushEvent::NewNotification {
        account_slug: "northwind".to_string(),
        id: "ntf_nw".to_string(),
        unread_count: 2,
    });
    let northwind_notification = sample_notification(
        "ntf_nw",
        "Build failed on main",
        Some("Check pipeline step 3"),
        Some("/issues/99"),
        None,
    );
    let northwind_outcome = center.handle_incoming_notification(
        &northwind_notification,
        "northwind",
        "Northwind",
        Some("acme"),
    );
    assert_eq!(northwind_outcome, DeliveryOutcome::Delivered);
    assert_eq!(center.total_unread(), 3);
    assert_eq!(bridge.last_badge_count(), Some(3));

    let sent = bridge.sent_notifications();
    assert_eq!(sent.len(), 1);
    assert_eq!(sent[0].account_slug, "northwind");
    assert_eq!(sent[0].account_name, "Northwind");
    assert_eq!(sent[0].title, "Northwind: Build failed on main");
    assert_eq!(sent[0].formatted_title(), "Northwind: Build failed on main");

    // Disabling mute_when_focused allows alerts even for the focused account.
    center.set_mute_when_focused(false);
    let unmuted_outcome = center.handle_incoming_notification(
        &acme_notification,
        "acme",
        "Acme Studio",
        Some("acme"),
    );
    assert_eq!(unmuted_outcome, DeliveryOutcome::Delivered);
    let sent = bridge.sent_notifications();
    assert_eq!(sent.len(), 2);
    assert_eq!(sent[1].title, "Acme Studio: New comment on #12");

    // Delivery errors from the OS bridge are reported cleanly as DeliveryOutcome::Failed.
    bridge.set_send_error(Some("D-Bus session unavailable".to_string()));
    let failed = center.handle_incoming_notification(
        &northwind_notification,
        "northwind",
        "Northwind",
        None,
    );
    assert_eq!(
        failed,
        DeliveryOutcome::Failed("D-Bus session unavailable".to_string())
    );
}

#[test]
fn multi_account_dock_badge_aggregates_unread_counts_across_push_events_and_removal() {
    let bridge = Arc::new(MockOsNotificationBridge::new());
    let mut center = NotificationCenter::new(Arc::clone(&bridge));

    assert_eq!(
        center.handle_push_event(&NotificationPushEvent::Joined {
            account_slug: "acme".to_string(),
            unread_count: 2,
        }),
        2
    );
    assert_eq!(
        center.handle_push_event(&NotificationPushEvent::Joined {
            account_slug: "northwind".to_string(),
            unread_count: 3,
        }),
        5
    );
    assert_eq!(
        center.handle_push_event(&NotificationPushEvent::NewNotification {
            account_slug: "northwind".to_string(),
            id: "ntf_10".to_string(),
            unread_count: 4,
        }),
        6
    );
    assert_eq!(
        center.handle_push_event(&NotificationPushEvent::MarkedRead {
            account_slug: "acme".to_string(),
            unread_count: 0,
        }),
        4
    );

    assert_eq!(center.unread_count("acme"), 0);
    assert_eq!(center.unread_count("northwind"), 4);
    assert_eq!(center.total_unread(), 4);

    // Removing a revoked/signed-out account subtracts its unread count and syncs badge.
    assert_eq!(center.remove_account("northwind"), 0);
    assert_eq!(center.unread_count("northwind"), 0);
    // Removing an unknown account does not emit a duplicate badge update.
    assert_eq!(center.remove_account("unknown"), 0);

    assert_eq!(bridge.badge_counts(), vec![2, 5, 6, 4, 0]);

    // Clearing all accounts resets the badge to 0.
    center.set_account_unread("acme", 5);
    center.clear_accounts();
    assert_eq!(center.total_unread(), 0);
    assert_eq!(bridge.badge_counts(), vec![2, 5, 6, 4, 0, 5, 0]);
}

#[test]
fn click_routing_matches_permitted_typed_routes_and_strips_account_prefixes() {
    let app = test_desktop_app();
    let access = AccountAccess::new(["files:view", "issues:view"], ["api:read"]);

    // Direct account-relative route path.
    let issue_notification =
        sample_notification("ntf_10", "Issue assigned", None, Some("/issues/42"), None);
    assert_eq!(
        resolve_notification_click(&app, "acme", &access, &issue_notification, None),
        NotificationClickTarget::OpenKeptRoute {
            account_slug: "acme".to_string(),
            route_key: IssueRoute::KEY,
            params: json!({ "id": "42" }),
        }
    );

    // Goodbase Phoenix dashboard-prefixed account path with query string.
    let prefixed_notification = sample_notification(
        "ntf_11",
        "Issue comment",
        None,
        Some("/dashboard/accounts/acme/issues/77?tab=comments"),
        None,
    );
    assert_eq!(
        resolve_notification_click(&app, "acme", &access, &prefixed_notification, None),
        NotificationClickTarget::OpenKeptRoute {
            account_slug: "acme".to_string(),
            route_key: IssueRoute::KEY,
            params: json!({ "id": "77" }),
        }
    );

    // Cross-account prefix must not strip a different account's slug.
    let cross_account = sample_notification(
        "ntf_12",
        "Wrong account path",
        None,
        Some("/dashboard/accounts/northwind/files"),
        None,
    );
    assert_eq!(
        resolve_notification_click(&app, "acme", &access, &cross_account, None),
        NotificationClickTarget::OpenInbox {
            account_slug: "acme".to_string(),
        }
    );

    // AccountAccess::from_me hydrates permissions and scopes from Me.
    let me = Me {
        principal_kind: "user".to_string(),
        user: Some(User {
            id: "usr_1".to_string(),
            email: "ada@example.com".to_string(),
            time_zone: None,
        }),
        service_account: None,
        credential: Credential {
            kind: "human_oauth".to_string(),
            id: "grt_1".to_string(),
            grant_id: Some("grt_1".to_string()),
            name: "Goodbase Desktop".to_string(),
            scopes: vec!["api:read".to_string()],
            expires_at: "2026-12-31T00:00:00Z".to_string(),
        },
        account: Account {
            id: "acc_1".to_string(),
            name: "Acme Studio".to_string(),
            slug: "acme".to_string(),
            time_zone: None,
            owner: false,
        },
        owner: false,
        permissions: vec!["files:view".to_string()],
    };
    let me_access = AccountAccess::from(&me);
    let files_notification =
        sample_notification("ntf_13", "File uploaded", None, Some("/files"), None);
    assert_eq!(
        resolve_notification_click(&app, "acme", &me_access, &files_notification, None),
        NotificationClickTarget::OpenKeptRoute {
            account_slug: "acme".to_string(),
            route_key: FilesRoute::KEY,
            params: serde_json::Value::Null,
        }
    );
}

#[test]
fn click_routing_handles_unpermitted_routes_web_urls_missing_paths_and_unsafe_schemes() {
    let app = test_desktop_app();
    let limited_access = AccountAccess::new(["files:view"], ["api:read"]);

    // Relative path to a screen the account cannot access falls back to the inbox.
    let unpermitted_relative =
        sample_notification("ntf_20", "Billing alert", None, Some("/billing"), None);
    assert_eq!(
        resolve_notification_click(&app, "acme", &limited_access, &unpermitted_relative, None),
        NotificationClickTarget::OpenInbox {
            account_slug: "acme".to_string(),
        }
    );

    // Missing OAuth scope also blocks the screen.
    let no_scope_access = AccountAccess::new(["files:view"], Vec::<String>::new());
    let files_notification =
        sample_notification("ntf_21", "File ready", None, Some("/files"), None);
    assert_eq!(
        resolve_notification_click(&app, "acme", &no_scope_access, &files_notification, None),
        NotificationClickTarget::OpenInbox {
            account_slug: "acme".to_string(),
        }
    );

    // Unmatched web-only HTTPS URL opens in the system browser (must not match OverviewRoute "/").
    let web_url_notification = sample_notification(
        "ntf_22",
        "Invoice ready",
        None,
        Some("https://billing.goodbase.test/"),
        None,
    );
    assert_eq!(
        resolve_notification_click(&app, "acme", &limited_access, &web_url_notification, None),
        NotificationClickTarget::OpenInBrowser {
            url: "https://billing.goodbase.test/".to_string(),
        }
    );

    // Missing path opens the account's Notifications inbox.
    let missing_path = sample_notification("ntf_23", "Welcome", None, None, None);
    assert_eq!(
        resolve_notification_click(&app, "acme", &limited_access, &missing_path, None),
        NotificationClickTarget::OpenInbox {
            account_slug: "acme".to_string(),
        }
    );

    // Non-HTTP(S) and protocol-relative schemes are never handed to the browser.
    for unsafe_path in [
        "javascript:alert(1)",
        "file:///etc/passwd",
        "//evil.example/files",
        "ftp://files.example/report.pdf",
    ] {
        let notification =
            sample_notification("ntf_unsafe", "Alert", None, Some(unsafe_path), None);
        assert_eq!(
            resolve_notification_click(&app, "acme", &limited_access, &notification, None),
            NotificationClickTarget::OpenInbox {
                account_slug: "acme".to_string(),
            },
            "expected unsafe path {unsafe_path:?} to fall back to inbox"
        );
    }
}

#[test]
fn click_routing_respects_custom_subject_resolver_precedence_and_permissions() {
    let app = test_desktop_app();
    let resolver: &SubjectResolver<'_> =
        &|subject: &NotificationSubject| match subject.kind.as_str() {
            "issue" => Some((IssueRoute::KEY, json!({ "id": subject.id }))),
            "invoice" => Some((BillingRoute::KEY, serde_json::Value::Null)),
            _ => None,
        };

    // Subject resolver runs BEFORE web URL fallback when the target screen is permitted.
    let issue_with_web_url = sample_notification(
        "ntf_30",
        "Issue updated",
        None,
        Some("https://app.goodbase.test/dashboard/accounts/acme/issues/88"),
        Some(NotificationSubject {
            kind: "issue".to_string(),
            id: "88".to_string(),
        }),
    );
    let full_access = AccountAccess::new(["issues:view", "files:view"], ["api:read"]);
    assert_eq!(
        resolve_notification_click(
            &app,
            "acme",
            &full_access,
            &issue_with_web_url,
            Some(resolver),
        ),
        NotificationClickTarget::OpenKeptRoute {
            account_slug: "acme".to_string(),
            route_key: IssueRoute::KEY,
            params: json!({ "id": "88" }),
        }
    );

    // When the subject resolver's screen is NOT permitted for the account,
    // it falls through to the web URL fallback.
    let invoice_with_web_url = sample_notification(
        "ntf_31",
        "Invoice due",
        None,
        Some("https://app.goodbase.test/dashboard/accounts/acme/billing"),
        Some(NotificationSubject {
            kind: "invoice".to_string(),
            id: "inv_9".to_string(),
        }),
    );
    assert_eq!(
        resolve_notification_click(
            &app,
            "acme",
            &full_access,
            &invoice_with_web_url,
            Some(resolver),
        ),
        NotificationClickTarget::OpenInBrowser {
            url: "https://app.goodbase.test/dashboard/accounts/acme/billing".to_string(),
        }
    );

    // Matched permitted account-relative path still takes priority over the subject resolver.
    let path_and_subject = sample_notification(
        "ntf_32",
        "Attachment added to issue",
        None,
        Some("/files"),
        Some(NotificationSubject {
            kind: "issue".to_string(),
            id: "88".to_string(),
        }),
    );
    assert_eq!(
        resolve_notification_click(
            &app,
            "acme",
            &full_access,
            &path_and_subject,
            Some(resolver),
        ),
        NotificationClickTarget::OpenKeptRoute {
            account_slug: "acme".to_string(),
            route_key: FilesRoute::KEY,
            params: serde_json::Value::Null,
        }
    );
}

#[test]
fn desktop_bridge_formats_account_prefixed_banners_without_double_prefixing() {
    let bridge = DesktopOsNotificationBridge::new("Goodbase Desktop");
    assert_eq!(bridge.app_name(), "Goodbase Desktop");
    assert_eq!(bridge.permission(), NotificationPermission::NotDetermined);
    assert_eq!(bridge.badge_count(), 0);

    bridge.set_badge_count(7);
    assert_eq!(bridge.badge_count(), 7);
    assert_eq!(bridge.request_permission(), NotificationPermission::Granted);
    assert_eq!(bridge.permission(), NotificationPermission::Granted);

    let raw_request = OsNotificationRequest {
        notification_id: "ntf_40".to_string(),
        account_slug: "northwind".to_string(),
        account_name: "Northwind".to_string(),
        title: "Deploy failed".to_string(),
        body: Some("Job #4 exited with status 1".to_string()),
        path: Some("/issues/4".to_string()),
    };
    let built = bridge.build_notification(&raw_request);
    assert_eq!(built.appname, "Goodbase Desktop");
    assert_eq!(built.summary, "Northwind: Deploy failed");
    assert_eq!(built.body, "Job #4 exited with status 1");

    // Pre-formatted titles are not prefixed twice.
    assert_eq!(
        format_account_banner_title("Northwind", "northwind", "Northwind: Deploy failed"),
        "Northwind: Deploy failed"
    );
    // Blank account names fall back to the account slug.
    assert_eq!(
        format_account_banner_title("   ", "northwind", "Deploy failed"),
        "northwind: Deploy failed"
    );
}
