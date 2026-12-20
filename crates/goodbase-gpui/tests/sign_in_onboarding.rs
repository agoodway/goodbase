extern crate gpui_kit as gpui;

use std::collections::VecDeque;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};

use goodbase_client::{Account, ApiError};
use goodbase_gpui::auth::AuthError;
use goodbase_gpui::onboarding::{
    Onboarding, OnboardingEvent, OnboardingHost, OnboardingHostEvent, OnboardingStage,
};
use goodbase_gpui::sign_in::{
    AccountResolution, LaunchMode, SessionExpiredLock, SignInStage, SignInState, SignInView,
    SignInViewEvent, account_initials, account_role_label,
};
use goodbase_gpui::testing::TestDesktop;
use goodbase_gpui::ui::{ThemePreference, apply_theme};
use goodbase_gpui::{Brand, DesktopApp, ServerPolicy};
use gpui_kit::component::Root;
use gpui_kit::{
    App, AppContext as _, Context, Entity, EventEmitter, Focusable as _, IntoElement,
    ParentElement as _, Render, TestAppContext, Window, div,
};

fn sample_account(slug: &str, name: &str, owner: bool) -> Account {
    Account {
        id: format!("acc_{slug}"),
        name: name.to_string(),
        slug: slug.to_string(),
        time_zone: Some("UTC".to_string()),
        owner,
    }
}

#[test]
fn server_policy_modes_resolve_initial_stage_and_enforce_https() {
    let mut fixed = SignInState::new(
        ServerPolicy::fixed("https://fixed.example.com/"),
        Some("https://ignored.example.com"),
        LaunchMode::FirstLaunch,
    );
    assert_eq!(fixed.stage(), SignInStage::Welcome);
    assert_eq!(
        fixed.server().map(|s| s.origin()),
        Some("https://fixed.example.com")
    );
    assert!(!fixed.can_change_server());
    assert!(!fixed.open_edit_server());
    assert_eq!(fixed.stage(), SignInStage::Welcome);

    let mut configurable = SignInState::new(
        ServerPolicy::configurable("https://cloud.example.com"),
        None,
        LaunchMode::FirstLaunch,
    );
    assert_eq!(configurable.stage(), SignInStage::Welcome);
    assert_eq!(
        configurable.server().map(|s| s.origin()),
        Some("https://cloud.example.com")
    );
    assert!(configurable.can_change_server());
    assert!(configurable.open_edit_server());
    assert_eq!(configurable.stage(), SignInStage::EditServer);

    let err = configurable
        .submit_server("http://insecure.example.com")
        .expect_err("plaintext http must be rejected");
    assert!(matches!(err, AuthError::InvalidServerUrl(_)));
    assert!(configurable.server_error().is_some());
    assert_eq!(configurable.stage(), SignInStage::EditServer);

    let validated = configurable
        .submit_server("studio.example.com")
        .expect("bare host normalizes to https");
    assert_eq!(validated.origin(), "https://studio.example.com");
    assert!(configurable.server_error().is_none());
    assert_eq!(configurable.stage(), SignInStage::Welcome);

    let configurable_saved = SignInState::new(
        ServerPolicy::configurable("https://cloud.example.com"),
        Some("https://custom.example.com"),
        LaunchMode::Returning,
    );
    assert_eq!(
        configurable_saved.server().map(|s| s.origin()),
        Some("https://custom.example.com")
    );

    let mut ask = SignInState::new(ServerPolicy::AskOnLaunch, None, LaunchMode::FirstLaunch);
    assert_eq!(ask.stage(), SignInStage::EditServer);
    assert!(ask.server().is_none());
    assert!(ask.can_change_server());
    assert!(!ask.cancel_edit_server());
    assert_eq!(ask.stage(), SignInStage::EditServer);
    assert!(ask.begin_sign_in().is_err());

    let saved = ask
        .submit_server("https://selfhosted.example.com:8443")
        .expect("valid https server");
    assert_eq!(saved.origin(), "https://selfhosted.example.com:8443");
    assert_eq!(ask.stage(), SignInStage::Welcome);

    let ask_returning = SignInState::new(
        ServerPolicy::AskOnLaunch,
        Some("https://selfhosted.example.com"),
        LaunchMode::Returning,
    );
    assert_eq!(ask_returning.stage(), SignInStage::Welcome);
}

#[test]
fn server_validation_handles_strict_https_and_localhost_dev_mode() {
    let default_state = SignInState::new(ServerPolicy::AskOnLaunch, None, LaunchMode::FirstLaunch);
    assert_eq!(
        default_state.allows_localhost_http(),
        cfg!(debug_assertions)
    );

    let mut strict = SignInState::new(
        ServerPolicy::configurable("http://localhost:4000"),
        None,
        LaunchMode::FirstLaunch,
    )
    .with_allow_localhost_http(false);
    assert!(!strict.allows_localhost_http());
    assert!(strict.server().is_none());
    assert_eq!(strict.stage(), SignInStage::EditServer);

    let strict_fallback = SignInState::new(
        ServerPolicy::configurable("https://cloud.example.com"),
        Some("http://localhost:4000"),
        LaunchMode::Returning,
    )
    .with_allow_localhost_http(false);
    assert_eq!(
        strict_fallback.server().map(|s| s.origin()),
        Some("https://cloud.example.com")
    );
    assert_eq!(strict_fallback.stage(), SignInStage::Welcome);

    let localhost_err = strict
        .submit_server("http://localhost:4000")
        .expect_err("strict mode rejects plaintext localhost");
    assert!(matches!(localhost_err, AuthError::InvalidServerUrl(_)));
    assert!(strict.server_error().is_some());
    assert_eq!(strict.stage(), SignInStage::EditServer);

    let loopback_err = strict
        .submit_server("http://127.0.0.1:4000")
        .expect_err("strict mode rejects plaintext 127.0.0.1");
    assert!(matches!(loopback_err, AuthError::InvalidServerUrl(_)));
    assert_eq!(strict.stage(), SignInStage::EditServer);

    let evil_err = strict
        .submit_server("http://evil.com")
        .expect_err("strict mode rejects plaintext non-localhost");
    assert!(matches!(evil_err, AuthError::InvalidServerUrl(_)));
    assert_eq!(strict.stage(), SignInStage::EditServer);

    let https_local = strict
        .submit_server("https://localhost:4443")
        .expect("https localhost remains valid in strict mode");
    assert_eq!(https_local.origin(), "https://localhost:4443");
    assert_eq!(strict.stage(), SignInStage::Welcome);

    let mut dev = SignInState::new(
        ServerPolicy::configurable("http://localhost:4000"),
        None,
        LaunchMode::FirstLaunch,
    )
    .with_allow_localhost_http(true);
    assert!(dev.allows_localhost_http());
    assert_eq!(
        dev.server().map(|s| s.origin()),
        Some("http://localhost:4000")
    );
    assert_eq!(dev.stage(), SignInStage::Welcome);

    let dev_saved = SignInState::new(
        ServerPolicy::AskOnLaunch,
        Some("http://127.0.0.1:4000"),
        LaunchMode::Returning,
    )
    .with_allow_localhost_http(true);
    assert_eq!(
        dev_saved.server().map(|s| s.origin()),
        Some("http://127.0.0.1:4000")
    );
    assert_eq!(dev_saved.stage(), SignInStage::Welcome);

    assert!(dev.open_edit_server());
    let local_submitted = dev
        .submit_server("http://localhost:4000/")
        .expect("dev mode accepts http localhost");
    assert_eq!(local_submitted.origin(), "http://localhost:4000");
    assert!(dev.server_error().is_none());
    assert_eq!(dev.stage(), SignInStage::Welcome);

    let loopback_submitted = dev
        .submit_server("http://127.0.0.1:4000")
        .expect("dev mode accepts http 127.0.0.1");
    assert_eq!(loopback_submitted.origin(), "http://127.0.0.1:4000");
    assert_eq!(dev.stage(), SignInStage::Welcome);

    let dev_evil_err = dev
        .submit_server("http://evil.com")
        .expect_err("dev mode still rejects plaintext non-localhost");
    assert!(matches!(dev_evil_err, AuthError::InvalidServerUrl(_)));
    assert!(dev.server_error().is_some());
    assert_eq!(dev.stage(), SignInStage::EditServer);
}

#[test]
fn account_resolution_handles_zero_one_many_returning_and_deep_links() {
    let acme = sample_account("acme", "Acme Corp", true);
    let beta = sample_account("beta", "Beta Labs", false);
    let gamma = sample_account("gamma", "Gamma Studio", false);

    assert_eq!(account_initials(&acme), "AC");
    assert_eq!(account_role_label(&acme), "Owner");
    assert_eq!(account_role_label(&beta), "Member");

    let mut state = SignInState::new(
        ServerPolicy::fixed("https://app.example.com"),
        None,
        LaunchMode::FirstLaunch,
    );
    assert_eq!(
        state.resolve_accounts(vec![], None, None),
        AccountResolution::None
    );
    assert_eq!(state.stage(), SignInStage::NoAccounts);

    assert_eq!(
        state.resolve_accounts(vec![acme.clone()], None, None),
        AccountResolution::Open(acme.clone())
    );

    let resolution = state.resolve_accounts(
        vec![acme.clone(), beta.clone(), gamma.clone()],
        Some("beta"),
        None,
    );
    assert_eq!(
        resolution,
        AccountResolution::Choose(vec![acme.clone(), beta.clone(), gamma.clone()])
    );
    assert_eq!(state.stage(), SignInStage::ChooseAccount);
    assert_eq!(state.selected_account_index(), 0);
    assert_eq!(state.confirm_selected(), Some(acme.clone()));

    state.select_next();
    assert_eq!(state.selected_account_index(), 1);
    assert_eq!(state.confirm_selected(), Some(beta.clone()));

    state.select_next();
    assert_eq!(state.selected_account_index(), 2);
    state.select_next();
    assert_eq!(state.selected_account_index(), 0);

    state.select_prev();
    assert_eq!(state.selected_account_index(), 2);
    assert_eq!(state.confirm_selected(), Some(gamma.clone()));

    let deep_link_res = state.resolve_accounts(
        vec![acme.clone(), beta.clone(), gamma.clone()],
        None,
        Some("gamma"),
    );
    assert_eq!(deep_link_res, AccountResolution::Open(gamma.clone()));

    let mut returning = SignInState::new(
        ServerPolicy::fixed("https://app.example.com"),
        None,
        LaunchMode::Returning,
    );
    assert_eq!(
        returning.resolve_accounts(vec![acme.clone(), beta.clone()], Some("beta"), None,),
        AccountResolution::Open(beta.clone())
    );

    assert_eq!(
        returning.resolve_accounts(vec![acme.clone(), beta.clone()], Some("revoked"), None,),
        AccountResolution::Choose(vec![acme.clone(), beta.clone()])
    );
    assert_eq!(returning.stage(), SignInStage::ChooseAccount);

    returning.open_account_picker(vec![acme.clone(), beta.clone()], Some("beta"));
    assert_eq!(returning.stage(), SignInStage::ChooseAccount);
    assert_eq!(returning.selected_account_index(), 1);
    assert_eq!(returning.confirm_selected(), Some(beta));
}

#[test]
fn browser_handoff_and_session_expired_lock_protect_content_until_reauthenticated() {
    let mut state = SignInState::new(
        ServerPolicy::fixed("https://app.example.com"),
        None,
        LaunchMode::FirstLaunch,
    );

    assert_eq!(state.begin_sign_in(), Ok(1));
    assert_eq!(state.stage(), SignInStage::WaitingForBrowser);
    assert_eq!(state.reopen_browser(), Ok(2));
    assert_eq!(state.attempt(), 2);
    state.mark_timed_out();
    assert_eq!(state.stage(), SignInStage::TimedOut);
    state.cancel_sign_in();
    assert_eq!(state.stage(), SignInStage::Welcome);

    state.enter_session_expired(Some("ada@example.com".to_string()));
    assert_eq!(state.stage(), SignInStage::SessionExpired);
    assert!(state.is_recovering_session());
    assert!(state.session_lock().is_locked());
    assert!(state.session_lock().hides_protected_content());
    assert_eq!(
        state.session_lock().identity_email(),
        Some("ada@example.com")
    );

    assert_eq!(state.begin_sign_in(), Ok(3));
    assert_eq!(state.stage(), SignInStage::WaitingForBrowser);
    assert!(state.session_lock().hides_protected_content());

    state.cancel_sign_in();
    assert_eq!(state.stage(), SignInStage::SessionExpired);
    assert!(state.session_lock().hides_protected_content());

    let acme = sample_account("acme", "Acme Corp", true);
    assert_eq!(
        state.resolve_accounts(vec![acme.clone()], Some("acme"), None),
        AccountResolution::Open(acme)
    );
    assert!(!state.session_lock().is_locked());
    assert!(!state.session_lock().hides_protected_content());
    assert!(!state.is_recovering_session());

    state.enter_session_expired(Some("ada@example.com".to_string()));
    assert!(state.session_lock().is_locked());
    state.sign_out();
    assert_eq!(state.stage(), SignInStage::Welcome);
    assert!(!state.session_lock().is_locked());
    assert_eq!(state.session_lock().identity_email(), None);
    assert_eq!(state.attempt(), 0);
    assert!(state.accounts().is_empty());

    let mut lock = SessionExpiredLock::new();
    assert!(!lock.hides_protected_content());
    lock.lock_with_reason(Some("ops@example.com".to_string()), "Refresh token revoked");
    assert!(lock.hides_protected_content());
    assert_eq!(lock.identity_email(), Some("ops@example.com"));
    assert_eq!(lock.reason(), Some("Refresh token revoked"));
    lock.unlock();
    assert!(!lock.hides_protected_content());
    assert_eq!(lock.reason(), None);
    lock.sign_out();
    assert_eq!(lock.identity_email(), None);
}

struct TestOnboardingView {
    step: usize,
}

impl EventEmitter<OnboardingEvent> for TestOnboardingView {}

impl Render for TestOnboardingView {
    fn render(&mut self, _window: &mut Window, _cx: &mut Context<Self>) -> impl IntoElement {
        div().child(format!("Onboarding step {}", self.step))
    }
}

#[gpui_kit::test]
fn onboarding_host_skips_immediately_when_unregistered(cx: &mut TestAppContext) {
    cx.update(|cx| {
        gpui_kit::init(cx);
        apply_theme(ThemePreference::Dark, None, cx);
    });

    let app = DesktopApp::new();
    let harness = TestDesktop::new(DesktopApp::new());
    let (account, _shell) =
        harness.account_context("acme", Vec::<String>::new(), Vec::<String>::new());

    let events: Arc<Mutex<Vec<OnboardingHostEvent>>> = Arc::new(Mutex::new(Vec::new()));
    let mut host_slot: Option<Entity<OnboardingHost>> = None;
    let mut sub_slot = None;

    let (_root, cx) = cx.add_window_view(|window, cx| {
        let host = cx.new(|cx| {
            OnboardingHost::new(
                &app,
                account,
                Some("goodbase://acme/files/42".to_string()),
                window,
                cx,
            )
        });
        let events_sink = Arc::clone(&events);
        let sub = App::subscribe(cx, &host, move |_host, event: &OnboardingHostEvent, _cx| {
            events_sink.lock().expect("events lock").push(event.clone());
        });
        host_slot = Some(host.clone());
        sub_slot = Some(sub);
        Root::new(host, window, cx)
    });

    let host = host_slot.expect("host created");
    let _sub = sub_slot.expect("subscription created");

    cx.update(|window, cx| {
        assert_eq!(host.read(cx).stage(), &OnboardingStage::Ready);
        assert!(host.read(cx).is_ready());
        assert!(!host.read(cx).has_mounted_view());
        assert_eq!(
            host.read(cx).pending_deep_link(),
            Some("goodbase://acme/files/42")
        );
        window.draw(cx).clear(cx);
    });

    assert_eq!(
        *events.lock().expect("events lock"),
        vec![OnboardingHostEvent::Ready {
            pending_deep_link: Some("goodbase://acme/files/42".to_string()),
        }]
    );
}

#[gpui_kit::test]
fn onboarding_host_enters_ready_without_mounting_view_when_check_is_ready(cx: &mut TestAppContext) {
    cx.update(|cx| {
        gpui_kit::init(cx);
        apply_theme(ThemePreference::Dark, None, cx);
    });

    let view_creations = Arc::new(AtomicUsize::new(0));
    let view_creations_for_fn = Arc::clone(&view_creations);

    let harness = TestDesktop::new(DesktopApp::new());
    let (account, _shell) =
        harness.account_context("acme", Vec::<String>::new(), Vec::<String>::new());

    let events: Arc<Mutex<Vec<OnboardingHostEvent>>> = Arc::new(Mutex::new(Vec::new()));
    let mut host_slot: Option<Entity<OnboardingHost>> = None;
    let mut sub_slot = None;

    let (_root, cx) = cx.add_window_view(|window, cx| {
        let host = cx.new(|cx| {
            OnboardingHost::with_typed(
                account,
                Some("goodbase://acme/files/99".to_string()),
                |_account| Box::pin(async { Ok(Onboarding::Ready) }),
                move |_account, _window, _cx| {
                    view_creations_for_fn.fetch_add(1, Ordering::SeqCst);
                    TestOnboardingView { step: 1 }
                },
                window,
                cx,
            )
        });
        let events_sink = Arc::clone(&events);
        let sub = App::subscribe(cx, &host, move |_host, event: &OnboardingHostEvent, _cx| {
            events_sink.lock().expect("events lock").push(event.clone());
        });
        host_slot = Some(host.clone());
        sub_slot = Some(sub);
        Root::new(host, window, cx)
    });

    let host = host_slot.expect("host created");
    let _sub = sub_slot.expect("subscription created");

    cx.update(|window, cx| {
        assert_eq!(host.read(cx).stage(), &OnboardingStage::Ready);
        assert!(!host.read(cx).has_mounted_view());
        assert_eq!(view_creations.load(Ordering::SeqCst), 0);
        window.draw(cx).clear(cx);
    });

    assert_eq!(
        *events.lock().expect("events lock"),
        vec![OnboardingHostEvent::Ready {
            pending_deep_link: Some("goodbase://acme/files/99".to_string()),
        }]
    );
}

#[gpui_kit::test]
fn onboarding_host_mounts_view_preserves_state_across_recheck_and_error_and_emits_ready(
    cx: &mut TestAppContext,
) {
    cx.update(|cx| {
        gpui_kit::init(cx);
        apply_theme(ThemePreference::Dark, None, cx);
    });

    let scripted: Arc<Mutex<VecDeque<Result<Onboarding, ApiError>>>> =
        Arc::new(Mutex::new(VecDeque::from([
            Ok(Onboarding::Required),
            Ok(Onboarding::Required),
            Err(ApiError::Transport("temporary network error".to_string())),
            Ok(Onboarding::Required),
            Ok(Onboarding::Ready),
        ])));
    let check_calls = Arc::new(AtomicUsize::new(0));
    let view_creations = Arc::new(AtomicUsize::new(0));

    let mut app = DesktopApp::new();
    let scripted_for_check = Arc::clone(&scripted);
    let check_calls_for_fn = Arc::clone(&check_calls);
    let view_creations_for_fn = Arc::clone(&view_creations);

    app.onboarding(
        move |_account| {
            check_calls_for_fn.fetch_add(1, Ordering::SeqCst);
            let next = scripted_for_check
                .lock()
                .expect("scripted lock")
                .pop_front()
                .expect("scripted onboarding check result");
            Box::pin(async move { next })
        },
        move |_account, _window, _cx| {
            view_creations_for_fn.fetch_add(1, Ordering::SeqCst);
            TestOnboardingView { step: 1 }
        },
    );

    let harness = TestDesktop::new(DesktopApp::new());
    let (account, _shell) =
        harness.account_context("acme", Vec::<String>::new(), Vec::<String>::new());

    let events: Arc<Mutex<Vec<OnboardingHostEvent>>> = Arc::new(Mutex::new(Vec::new()));
    let mut host_slot: Option<Entity<OnboardingHost>> = None;
    let mut sub_slot = None;

    let (_root, cx) = cx.add_window_view(|window, cx| {
        let host = cx.new(|cx| {
            OnboardingHost::new_typed::<TestOnboardingView>(
                &app,
                account,
                Some("goodbase://acme/issues/7".to_string()),
                window,
                cx,
            )
        });
        let events_sink = Arc::clone(&events);
        let sub = App::subscribe(cx, &host, move |_host, event: &OnboardingHostEvent, _cx| {
            events_sink.lock().expect("events lock").push(event.clone());
        });
        host_slot = Some(host.clone());
        sub_slot = Some(sub);
        Root::new(host, window, cx)
    });

    let host = host_slot.expect("host created");
    let _sub = sub_slot.expect("subscription created");

    let (wizard, wizard_id) = cx.update(|window, cx| {
        assert_eq!(check_calls.load(Ordering::SeqCst), 1);
        assert_eq!(view_creations.load(Ordering::SeqCst), 1);
        assert_eq!(host.read(cx).stage(), &OnboardingStage::ShowingView);
        assert!(events.lock().expect("events lock").is_empty());

        let wizard = host
            .read(cx)
            .mounted_view_entity::<TestOnboardingView>()
            .expect("onboarding view mounted");
        let wizard_id = host
            .read(cx)
            .mounted_view_entity_id()
            .expect("mounted view id");
        assert_eq!(wizard.entity_id(), wizard_id);
        assert_eq!(wizard.read(cx).step, 1);

        window.draw(cx).clear(cx);
        (wizard, wizard_id)
    });

    cx.update(|_window, cx| {
        wizard.update(cx, |view, cx| {
            view.step = 2;
            cx.emit(OnboardingEvent::Recheck);
        });
    });
    cx.run_until_parked();

    cx.update(|window, cx| {
        assert_eq!(check_calls.load(Ordering::SeqCst), 2);
        assert_eq!(view_creations.load(Ordering::SeqCst), 1);
        assert_eq!(host.read(cx).stage(), &OnboardingStage::ShowingView);
        assert_eq!(host.read(cx).mounted_view_entity_id(), Some(wizard_id));
        assert_eq!(wizard.read(cx).step, 2);
        assert!(events.lock().expect("events lock").is_empty());
        window.draw(cx).clear(cx);
    });

    cx.update(|_window, cx| {
        wizard.update(cx, |_view, cx| {
            cx.emit(OnboardingEvent::Recheck);
        });
    });
    cx.run_until_parked();

    cx.update(|window, cx| {
        assert_eq!(check_calls.load(Ordering::SeqCst), 3);
        assert!(matches!(host.read(cx).stage(), OnboardingStage::Error(_)));
        assert_eq!(host.read(cx).mounted_view_entity_id(), Some(wizard_id));
        assert_eq!(wizard.read(cx).step, 2);
        window.draw(cx).clear(cx);
    });

    cx.update(|window, cx| {
        host.update(cx, |host, cx| host.retry(window, cx));
    });
    cx.run_until_parked();

    cx.update(|window, cx| {
        assert_eq!(check_calls.load(Ordering::SeqCst), 4);
        assert_eq!(view_creations.load(Ordering::SeqCst), 1);
        assert_eq!(host.read(cx).stage(), &OnboardingStage::ShowingView);
        assert_eq!(host.read(cx).mounted_view_entity_id(), Some(wizard_id));
        assert_eq!(wizard.read(cx).step, 2);
        window.draw(cx).clear(cx);
    });

    cx.update(|_window, cx| {
        wizard.update(cx, |view, cx| {
            view.step = 3;
            cx.emit(OnboardingEvent::Recheck);
        });
    });
    cx.run_until_parked();

    cx.update(|window, cx| {
        assert_eq!(check_calls.load(Ordering::SeqCst), 5);
        assert_eq!(host.read(cx).stage(), &OnboardingStage::Ready);
        assert!(host.read(cx).is_ready());
        assert_eq!(
            host.read(cx).pending_deep_link(),
            Some("goodbase://acme/issues/7")
        );
        window.draw(cx).clear(cx);
    });

    assert_eq!(
        *events.lock().expect("events lock"),
        vec![OnboardingHostEvent::Ready {
            pending_deep_link: Some("goodbase://acme/issues/7".to_string()),
        }]
    );
}

#[gpui_kit::test]
fn onboarding_host_new_wires_recheck_from_desktop_app_registration(cx: &mut TestAppContext) {
    cx.update(|cx| {
        gpui_kit::init(cx);
        apply_theme(ThemePreference::Dark, None, cx);
    });

    let scripted: Arc<Mutex<VecDeque<Result<Onboarding, ApiError>>>> =
        Arc::new(Mutex::new(VecDeque::from([
            Ok(Onboarding::Required),
            Ok(Onboarding::Ready),
        ])));
    let check_calls = Arc::new(AtomicUsize::new(0));
    let view_creations = Arc::new(AtomicUsize::new(0));

    let mut app = DesktopApp::new();
    let scripted_for_check = Arc::clone(&scripted);
    let check_calls_for_fn = Arc::clone(&check_calls);
    let view_creations_for_fn = Arc::clone(&view_creations);

    app.onboarding(
        move |_account| {
            check_calls_for_fn.fetch_add(1, Ordering::SeqCst);
            let next = scripted_for_check
                .lock()
                .expect("scripted lock")
                .pop_front()
                .expect("scripted onboarding check result");
            Box::pin(async move { next })
        },
        move |_account, _window, _cx| {
            view_creations_for_fn.fetch_add(1, Ordering::SeqCst);
            TestOnboardingView { step: 1 }
        },
    );

    let harness = TestDesktop::new(DesktopApp::new());
    let (account, _shell) =
        harness.account_context("acme", Vec::<String>::new(), Vec::<String>::new());

    let events: Arc<Mutex<Vec<OnboardingHostEvent>>> = Arc::new(Mutex::new(Vec::new()));
    let mut host_slot: Option<Entity<OnboardingHost>> = None;
    let mut sub_slot = None;

    let (_root, cx) = cx.add_window_view(|window, cx| {
        let host = cx.new(|cx| {
            OnboardingHost::new(
                &app,
                account,
                Some("goodbase://acme/files/123".to_string()),
                window,
                cx,
            )
        });
        let events_sink = Arc::clone(&events);
        let sub = App::subscribe(cx, &host, move |_host, event: &OnboardingHostEvent, _cx| {
            events_sink.lock().expect("events lock").push(event.clone());
        });
        host_slot = Some(host.clone());
        sub_slot = Some(sub);
        Root::new(host, window, cx)
    });

    let host = host_slot.expect("host created");
    let _sub = sub_slot.expect("subscription created");

    let wizard = cx.update(|window, cx| {
        assert_eq!(check_calls.load(Ordering::SeqCst), 1);
        assert_eq!(view_creations.load(Ordering::SeqCst), 1);
        assert_eq!(host.read(cx).stage(), &OnboardingStage::ShowingView);
        assert!(events.lock().expect("events lock").is_empty());

        let wizard = host
            .read(cx)
            .mounted_view_entity::<TestOnboardingView>()
            .expect("onboarding view mounted");
        window.draw(cx).clear(cx);
        wizard
    });

    cx.update(|_window, cx| {
        wizard.update(cx, |view, cx| {
            view.step = 2;
            cx.emit(OnboardingEvent::Recheck);
        });
    });
    cx.run_until_parked();

    cx.update(|window, cx| {
        assert_eq!(check_calls.load(Ordering::SeqCst), 2);
        assert_eq!(view_creations.load(Ordering::SeqCst), 1);
        assert_eq!(host.read(cx).stage(), &OnboardingStage::Ready);
        assert!(host.read(cx).is_ready());
        assert_eq!(
            host.read(cx).pending_deep_link(),
            Some("goodbase://acme/files/123")
        );
        window.draw(cx).clear(cx);
    });

    assert_eq!(
        *events.lock().expect("events lock"),
        vec![OnboardingHostEvent::Ready {
            pending_deep_link: Some("goodbase://acme/files/123".to_string()),
        }]
    );
}

#[gpui_kit::test]
fn sign_in_view_renders_every_stage_cleanly_and_handles_keyboard_chooser(cx: &mut TestAppContext) {
    cx.update(|cx| {
        gpui_kit::init(cx);
        apply_theme(ThemePreference::Dark, None, cx);
    });

    let acme = sample_account("acme", "Acme Corp", true);
    let beta = sample_account("beta", "Beta Labs", false);
    let initial_state = SignInState::new(
        ServerPolicy::configurable("https://app.example.com"),
        None,
        LaunchMode::FirstLaunch,
    );

    let events: Arc<Mutex<Vec<SignInViewEvent>>> = Arc::new(Mutex::new(Vec::new()));
    let mut view_slot: Option<Entity<SignInView>> = None;
    let mut sub_slot = None;

    let (_root, cx) = cx.add_window_view(|window, cx| {
        let view = cx.new(|cx| SignInView::new(Brand::default(), initial_state, window, cx));
        let events_sink = Arc::clone(&events);
        let sub = App::subscribe(cx, &view, move |_view, event: &SignInViewEvent, _cx| {
            events_sink.lock().expect("events lock").push(event.clone());
        });
        view_slot = Some(view.clone());
        sub_slot = Some(sub);
        Root::new(view, window, cx)
    });

    let view = view_slot.expect("sign-in view created");
    let _sub = sub_slot.expect("subscription created");

    cx.update(|window, cx| {
        for stage in [
            SignInStage::Welcome,
            SignInStage::EditServer,
            SignInStage::WaitingForBrowser,
            SignInStage::TimedOut,
            SignInStage::NoAccounts,
            SignInStage::SessionExpired,
            SignInStage::Offline,
        ] {
            view.update(cx, |view, cx| {
                if stage == SignInStage::SessionExpired {
                    view.enter_session_expired(Some("ada@example.com".to_string()), cx);
                } else {
                    view.set_stage(stage, cx);
                }
            });
            window.draw(cx).clear(cx);
        }

        apply_theme(ThemePreference::Light, Some(window), cx);
        view.update(cx, |view, cx| {
            view.state_mut().sign_out();
            let resolution =
                view.resolve_accounts(vec![acme.clone(), beta.clone()], None, None, cx);
            assert_eq!(
                resolution,
                AccountResolution::Choose(vec![acme.clone(), beta.clone()])
            );
            assert_eq!(view.stage(), SignInStage::ChooseAccount);
        });

        let focus_handle = view.read(cx).focus_handle(cx);
        window.focus(&focus_handle, cx);
        window.draw(cx).clear(cx);
    });

    cx.simulate_keystrokes("down enter");

    let recorded = events.lock().expect("events lock");
    assert!(
        recorded.contains(&SignInViewEvent::AccountSelected(beta)),
        "expected AccountSelected(beta), got {recorded:?}"
    );
}
