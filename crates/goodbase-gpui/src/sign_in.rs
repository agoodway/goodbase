//! Native welcome window, browser handoff waiting view, explicit account chooser,
//! zero-account guidance, and expired-session reconnect overlay.

use goodbase_client::Account;
use gpui_kit::component::button::{Button, ButtonVariants as _};
use gpui_kit::component::input::{Input, InputEvent, InputState};
use gpui_kit::prelude::FluentBuilder as _;
use gpui_kit::{
    AppContext as _, ClickEvent, Context, Div, Entity, EventEmitter, FocusHandle, Focusable,
    FontWeight, Global, InteractiveElement as _, IntoElement, KeyDownEvent, ParentElement as _,
    Render, StatefulInteractiveElement as _, Styled as _, Subscription, Window, div, px,
};

use crate::auth::{
    AuthError, ValidatedServer, resolve_initial_server, resolve_initial_server_allowing_localhost,
    validate_server_url, validate_server_url_allowing_localhost,
};
use crate::ui::{
    CompactMetrics, FONT_MONO, FONT_SANS, GoodbaseColors, StatusLampState, account_tile,
    brand_mark, empty_state, error_panel, status_lamp,
};
use crate::{Brand, ServerPolicy};

/// Top-level authentication flow stage displayed before an account shell opens.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum SignInStage {
    #[default]
    Welcome,
    EditServer,
    WaitingForBrowser,
    TimedOut,
    ChooseAccount,
    NoAccounts,
    SessionExpired,
    Offline,
}

/// Startup context controlling initial stage resolution and account auto-open behavior.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum LaunchMode {
    #[default]
    FirstLaunch,
    Returning,
    SessionExpired,
    Offline,
}

/// Outcome of resolving accessible accounts after authentication or launch.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum AccountResolution {
    /// Immediately open this account without showing the chooser.
    Open(Account),
    /// Prompt the user to choose from two or more accessible accounts.
    Choose(Vec<Account>),
    /// The signed-in user currently has zero accessible accounts.
    None,
}

/// Shared session lock state raised whenever a `401` refresh fails so every
/// open account window hides protected content behind a single reconnect prompt
/// until reauthenticated or signed out.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct SessionExpiredLock {
    pub locked: bool,
    pub identity_email: Option<String>,
    reason: Option<String>,
}

impl Global for SessionExpiredLock {}

impl SessionExpiredLock {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn is_locked(&self) -> bool {
        self.locked
    }

    /// Returns `true` when open account windows must hide protected content
    /// behind the reconnect overlay.
    pub fn hides_protected_content(&self) -> bool {
        self.locked
    }

    pub fn identity_email(&self) -> Option<&str> {
        self.identity_email.as_deref()
    }

    pub fn reason(&self) -> Option<&str> {
        self.reason.as_deref()
    }

    /// Locks all open windows until the user completes reauthentication or signs out.
    pub fn lock(&mut self, identity_email: Option<String>) {
        self.locked = true;
        if identity_email.is_some() {
            self.identity_email = identity_email;
        }
    }

    /// Locks all open windows with an explicit user-facing reason message.
    pub fn lock_with_reason(&mut self, identity_email: Option<String>, reason: impl Into<String>) {
        self.lock(identity_email);
        self.reason = Some(reason.into());
    }

    /// Clears the lock after successful reauthentication.
    pub fn unlock(&mut self) {
        self.locked = false;
        self.reason = None;
    }

    /// Clears the lock, stored identity metadata, and reason on explicit sign-out.
    pub fn sign_out(&mut self) {
        self.locked = false;
        self.identity_email = None;
        self.reason = None;
    }
}

fn resolve_server_for_policy(
    policy: &ServerPolicy,
    saved_server: Option<&str>,
    allow_localhost_http: bool,
) -> Option<ValidatedServer> {
    if allow_localhost_http {
        resolve_initial_server_allowing_localhost(policy, saved_server)
    } else {
        resolve_initial_server(policy, saved_server)
    }
}

fn initial_server_draft(
    policy: &ServerPolicy,
    saved_server: Option<&str>,
    server: Option<&ValidatedServer>,
) -> String {
    server
        .map(|validated| validated.origin.clone())
        .or_else(|| match policy {
            ServerPolicy::Fixed(url) => Some(url.clone()),
            ServerPolicy::Configurable { default } => Some(default.clone()),
            ServerPolicy::AskOnLaunch => saved_server.map(str::to_string),
        })
        .unwrap_or_default()
}

fn initial_stage(has_server: bool, launch_mode: LaunchMode) -> SignInStage {
    if !has_server {
        SignInStage::EditServer
    } else {
        match launch_mode {
            LaunchMode::FirstLaunch | LaunchMode::Returning => SignInStage::Welcome,
            LaunchMode::SessionExpired => SignInStage::SessionExpired,
            LaunchMode::Offline => SignInStage::Offline,
        }
    }
}

/// Pure, testable sign-in state machine managing server policy resolution,
/// browser handoff attempts, post-auth account resolution, keyboard chooser
/// selection, and expired-session lock recovery.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SignInState {
    server_policy: ServerPolicy,
    saved_server: Option<String>,
    launch_mode: LaunchMode,
    allow_localhost_http: bool,
    stage: SignInStage,
    server: Option<ValidatedServer>,
    server_draft: String,
    server_error: Option<String>,
    error: Option<String>,
    attempt: u32,
    recovering_session: bool,
    session_lock: SessionExpiredLock,
    accounts: Vec<Account>,
    selected_account_index: usize,
}

impl SignInState {
    /// Resolves the initial [`SignInStage`] and server target from [`ServerPolicy`],
    /// an optional previously saved server origin, and the [`LaunchMode`].
    ///
    /// Permits plaintext loopback HTTP (`localhost` / `127.0.0.1` / `[::1]`) in
    /// debug builds and enforces strict HTTPS in release builds; override with
    /// [`Self::with_allow_localhost_http`].
    pub fn new(
        server_policy: ServerPolicy,
        saved_server: Option<&str>,
        launch_mode: LaunchMode,
    ) -> Self {
        let allow_localhost_http = cfg!(debug_assertions);
        let saved_server_owned = saved_server.map(str::to_string);
        let server = resolve_server_for_policy(&server_policy, saved_server, allow_localhost_http);
        let server_draft = initial_server_draft(&server_policy, saved_server, server.as_ref());

        let recovering_session = matches!(launch_mode, LaunchMode::SessionExpired);
        let mut session_lock = SessionExpiredLock::new();
        if recovering_session {
            session_lock.lock(None);
        }

        let stage = initial_stage(server.is_some(), launch_mode);

        Self {
            server_policy,
            saved_server: saved_server_owned,
            launch_mode,
            allow_localhost_http,
            stage,
            server,
            server_draft,
            server_error: None,
            error: None,
            attempt: 0,
            recovering_session,
            session_lock,
            accounts: Vec::new(),
            selected_account_index: 0,
        }
    }

    /// Overrides whether plaintext loopback HTTP origins (`http://localhost:<port>`,
    /// `http://127.0.0.1:<port>`, `http://[::1]:<port>`) are accepted, re-resolving
    /// the initial server target and stage under the updated policy.
    pub fn with_allow_localhost_http(mut self, allow: bool) -> Self {
        if self.allow_localhost_http == allow {
            return self;
        }
        self.allow_localhost_http = allow;
        let server =
            resolve_server_for_policy(&self.server_policy, self.saved_server.as_deref(), allow);
        self.server_draft = initial_server_draft(
            &self.server_policy,
            self.saved_server.as_deref(),
            server.as_ref(),
        );
        self.server = server;
        self.server_error = None;
        self.stage = initial_stage(self.server.is_some(), self.launch_mode);
        self
    }

    pub fn allows_localhost_http(&self) -> bool {
        self.allow_localhost_http
    }

    pub fn stage(&self) -> SignInStage {
        self.stage
    }

    pub fn set_stage(&mut self, stage: SignInStage) {
        self.stage = stage;
    }

    pub fn launch_mode(&self) -> LaunchMode {
        self.launch_mode
    }

    pub fn server_policy(&self) -> &ServerPolicy {
        &self.server_policy
    }

    pub fn server(&self) -> Option<&ValidatedServer> {
        self.server.as_ref()
    }

    pub fn server_draft(&self) -> &str {
        &self.server_draft
    }

    pub fn server_error(&self) -> Option<&str> {
        self.server_error.as_deref()
    }

    pub fn error(&self) -> Option<&str> {
        self.error.as_deref()
    }

    pub fn set_error(&mut self, error: Option<String>) {
        self.error = error;
    }

    pub fn attempt(&self) -> u32 {
        self.attempt
    }

    pub fn is_recovering_session(&self) -> bool {
        self.recovering_session
    }

    pub fn session_lock(&self) -> &SessionExpiredLock {
        &self.session_lock
    }

    pub fn session_lock_mut(&mut self) -> &mut SessionExpiredLock {
        &mut self.session_lock
    }

    /// Returns `true` when the active [`ServerPolicy`] permits changing the server URL.
    pub fn can_change_server(&self) -> bool {
        !matches!(self.server_policy, ServerPolicy::Fixed(_))
    }

    /// Transitions into [`SignInStage::EditServer`] when permitted by [`ServerPolicy`].
    pub fn open_edit_server(&mut self) -> bool {
        if !self.can_change_server() {
            return false;
        }
        if let Some(server) = &self.server {
            self.server_draft = server.origin.clone();
        }
        self.server_error = None;
        self.stage = SignInStage::EditServer;
        true
    }

    pub fn set_server_draft(&mut self, draft: impl Into<String>) {
        self.server_draft = draft.into();
        self.server_error = None;
    }

    /// Validates `input` as a Goodbase server URL (permitting loopback HTTP
    /// when `allow_localhost_http` is enabled) and returns to the sign-in or
    /// reconnect stage on success.
    pub fn submit_server(&mut self, input: &str) -> Result<&ValidatedServer, AuthError> {
        let trimmed = input.trim();
        self.server_draft = trimmed.to_string();

        let validation = if self.allow_localhost_http {
            validate_server_url_allowing_localhost(trimmed)
        } else {
            validate_server_url(trimmed)
        };

        match validation {
            Ok(validated) => {
                self.server_draft = validated.origin.clone();
                self.server_error = None;
                self.error = None;
                self.stage = if self.recovering_session {
                    SignInStage::SessionExpired
                } else {
                    SignInStage::Welcome
                };
                Ok(self.server.insert(validated))
            }
            Err(err) => {
                self.server_error = Some(err.to_string());
                self.stage = SignInStage::EditServer;
                Err(err)
            }
        }
    }

    /// Cancels server editing and returns to the previous stage if a valid server
    /// is already configured.
    pub fn cancel_edit_server(&mut self) -> bool {
        if self.server.is_none() {
            return false;
        }
        self.server_error = None;
        if let Some(server) = &self.server {
            self.server_draft = server.origin.clone();
        }
        self.stage = if self.recovering_session {
            SignInStage::SessionExpired
        } else {
            SignInStage::Welcome
        };
        true
    }

    /// Starts a browser OAuth handoff, incrementing the attempt counter and
    /// entering [`SignInStage::WaitingForBrowser`].
    pub fn begin_sign_in(&mut self) -> Result<u32, AuthError> {
        if self.server.is_none() {
            self.stage = SignInStage::EditServer;
            return Err(AuthError::InvalidServerUrl(
                "configure a valid HTTPS server address before signing in".to_string(),
            ));
        }
        self.attempt = self.attempt.saturating_add(1);
        self.error = None;
        self.stage = SignInStage::WaitingForBrowser;
        Ok(self.attempt)
    }

    /// Reopens the browser handoff while waiting (or after timing out), incrementing
    /// the attempt counter.
    pub fn reopen_browser(&mut self) -> Result<u32, AuthError> {
        self.begin_sign_in()
    }

    /// Cancels an active or timed-out browser handoff, returning to
    /// [`SignInStage::SessionExpired`] when recovering an expired session,
    /// or [`SignInStage::Welcome`] otherwise.
    pub fn cancel_sign_in(&mut self) {
        self.error = None;
        self.stage = if self.recovering_session || self.session_lock.is_locked() {
            SignInStage::SessionExpired
        } else if self.server.is_some() {
            SignInStage::Welcome
        } else {
            SignInStage::EditServer
        };
    }

    /// Transitions the flow to [`SignInStage::TimedOut`] when the browser callback
    /// does not arrive in time.
    pub fn mark_timed_out(&mut self) {
        self.stage = SignInStage::TimedOut;
    }

    /// Transitions to [`SignInStage::Offline`] with an optional diagnostic message.
    pub fn mark_offline(&mut self, detail: Option<String>) {
        self.error = detail;
        self.stage = SignInStage::Offline;
    }

    /// Leaves [`SignInStage::Offline`] to retry connecting.
    pub fn retry_from_offline(&mut self) {
        self.error = None;
        self.stage = if self.recovering_session || self.session_lock.is_locked() {
            SignInStage::SessionExpired
        } else if self.server.is_some() {
            SignInStage::Welcome
        } else {
            SignInStage::EditServer
        };
    }

    /// Engages [`SessionExpiredLock`] and transitions to [`SignInStage::SessionExpired`],
    /// hiding protected content across open windows until reauthenticated or signed out.
    pub fn enter_session_expired(&mut self, identity_email: Option<String>) {
        self.recovering_session = true;
        self.session_lock.lock(identity_email);
        self.error = None;
        self.stage = SignInStage::SessionExpired;
    }

    /// Releases [`SessionExpiredLock`] after reauthentication succeeds.
    pub fn complete_reauthentication(&mut self) {
        self.recovering_session = false;
        self.session_lock.unlock();
        self.error = None;
    }

    /// Signs out completely, clearing [`SessionExpiredLock`], cached accounts,
    /// attempt count, and returning to [`SignInStage::Welcome`] (or [`SignInStage::EditServer`]
    /// if no valid server is configured).
    pub fn sign_out(&mut self) {
        self.recovering_session = false;
        self.session_lock.sign_out();
        self.accounts.clear();
        self.selected_account_index = 0;
        self.error = None;
        self.attempt = 0;
        self.stage = if self.server.is_some() {
            SignInStage::Welcome
        } else {
            SignInStage::EditServer
        };
    }

    /// Resolves which account to open after authentication succeeds:
    /// 1. If `deep_link_slug` matches an accessible account, open it immediately.
    /// 2. If returning (or recovering a session) and `last_active_slug` is still
    ///    accessible, open it immediately.
    /// 3. With 0 accounts, transition to [`SignInStage::NoAccounts`].
    /// 4. With 1 account, open it immediately.
    /// 5. With 2+ accounts, transition to [`SignInStage::ChooseAccount`].
    pub fn resolve_accounts(
        &mut self,
        accounts: Vec<Account>,
        last_active_slug: Option<&str>,
        deep_link_slug: Option<&str>,
    ) -> AccountResolution {
        self.complete_reauthentication();

        if let Some(target_slug) = deep_link_slug
            && let Some(index) = accounts.iter().position(|acc| acc.slug == target_slug)
        {
            let target = accounts[index].clone();
            self.accounts = accounts;
            self.selected_account_index = index;
            return AccountResolution::Open(target);
        }

        if self.launch_mode != LaunchMode::FirstLaunch
            && let Some(last_slug) = last_active_slug
            && let Some(index) = accounts.iter().position(|acc| acc.slug == last_slug)
        {
            let target = accounts[index].clone();
            self.accounts = accounts;
            self.selected_account_index = index;
            return AccountResolution::Open(target);
        }

        match accounts.len() {
            0 => {
                self.accounts.clear();
                self.selected_account_index = 0;
                self.stage = SignInStage::NoAccounts;
                AccountResolution::None
            }
            1 => {
                let only = accounts[0].clone();
                self.accounts = accounts;
                self.selected_account_index = 0;
                AccountResolution::Open(only)
            }
            _ => {
                self.accounts = accounts;
                self.selected_account_index = 0;
                self.stage = SignInStage::ChooseAccount;
                AccountResolution::Choose(self.accounts.clone())
            }
        }
    }

    /// Reuses the explicit chooser flow as a new-window account picker,
    /// pre-selecting `current_slug` when present.
    pub fn open_account_picker(&mut self, accounts: Vec<Account>, current_slug: Option<&str>) {
        if accounts.is_empty() {
            self.accounts.clear();
            self.selected_account_index = 0;
            self.stage = SignInStage::NoAccounts;
            return;
        }
        let selected = current_slug
            .and_then(|slug| accounts.iter().position(|acc| acc.slug == slug))
            .unwrap_or(0);
        self.accounts = accounts;
        self.selected_account_index = selected;
        self.stage = SignInStage::ChooseAccount;
    }

    pub fn accounts(&self) -> &[Account] {
        &self.accounts
    }

    pub fn selected_account_index(&self) -> usize {
        self.selected_account_index
    }

    pub fn selected_account(&self) -> Option<&Account> {
        self.accounts.get(self.selected_account_index)
    }

    /// Advances chooser keyboard selection to the next account (wrapping around).
    pub fn select_next(&mut self) {
        if self.accounts.is_empty() {
            self.selected_account_index = 0;
            return;
        }
        self.selected_account_index = (self.selected_account_index + 1) % self.accounts.len();
    }

    /// Moves chooser keyboard selection to the previous account (wrapping around).
    pub fn select_prev(&mut self) {
        if self.accounts.is_empty() {
            self.selected_account_index = 0;
            return;
        }
        self.selected_account_index = if self.selected_account_index == 0 {
            self.accounts.len() - 1
        } else {
            self.selected_account_index - 1
        };
    }

    pub fn select_index(&mut self, index: usize) {
        if index < self.accounts.len() {
            self.selected_account_index = index;
        }
    }

    /// Confirms the currently highlighted account when in [`SignInStage::ChooseAccount`].
    pub fn confirm_selected(&self) -> Option<Account> {
        if self.stage != SignInStage::ChooseAccount {
            return None;
        }
        self.selected_account().cloned()
    }
}

/// Derives up to two uppercase initials for an [`Account`] badge.
pub fn account_initials(account: &Account) -> String {
    let source = if account.name.trim().is_empty() {
        account.slug.as_str()
    } else {
        account.name.as_str()
    };

    let words: Vec<&str> = source
        .split(|c: char| !c.is_alphanumeric())
        .filter(|segment| !segment.is_empty())
        .collect();

    let mut initials = String::new();
    if words.len() >= 2 {
        for word in words.iter().take(2) {
            if let Some(ch) = word.chars().next() {
                initials.extend(ch.to_uppercase());
            }
        }
    } else if let Some(word) = words.first() {
        for ch in word.chars().take(2) {
            initials.extend(ch.to_uppercase());
        }
    }

    if initials.is_empty() {
        "GB".to_string()
    } else {
        initials
    }
}

/// Returns the compact display role label for an [`Account`].
pub fn account_role_label(account: &Account) -> &'static str {
    if account.owner { "Owner" } else { "Member" }
}

/// User-triggered actions emitted by [`SignInView`] to the enclosing window or
/// auth runtime coordinator.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum SignInViewEvent {
    ServerChanged(ValidatedServer),
    BeginSignIn {
        server: ValidatedServer,
        attempt: u32,
    },
    ReopenBrowser {
        server: ValidatedServer,
        attempt: u32,
    },
    CancelSignIn,
    AccountSelected(Account),
    RecheckAccounts,
    RetryConnection,
    SignOut,
}

/// Compact native GPUI view rendering every [`SignInStage`] using Goodbase's
/// `DESIGN.md` tokens and shared widgets.
pub struct SignInView {
    brand: Brand,
    state: SignInState,
    focus_handle: FocusHandle,
    server_input: Entity<InputState>,
    _subscriptions: Vec<Subscription>,
}

impl EventEmitter<SignInViewEvent> for SignInView {}

impl Focusable for SignInView {
    fn focus_handle(&self, _cx: &gpui_kit::App) -> FocusHandle {
        self.focus_handle.clone()
    }
}

impl SignInView {
    pub fn new(
        brand: Brand,
        state: SignInState,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> Self {
        let initial_draft = state.server_draft().to_string();
        let server_input = cx.new(|cx| {
            InputState::new(window, cx)
                .placeholder("https://app.example.com")
                .default_value(initial_draft)
        });

        let input_subscription = cx.subscribe_in(
            &server_input,
            window,
            |this, input, event, window, cx| match event {
                InputEvent::Change => {
                    let value = input.read(cx).value().to_string();
                    this.state.set_server_draft(value);
                    cx.notify();
                }
                InputEvent::PressEnter { .. } => {
                    let _ = this.trigger_submit_server(window, cx);
                }
                InputEvent::Focus | InputEvent::Blur => {}
            },
        );

        Self {
            brand,
            state,
            focus_handle: cx.focus_handle(),
            server_input,
            _subscriptions: vec![input_subscription],
        }
    }

    pub fn state(&self) -> &SignInState {
        &self.state
    }

    pub fn state_mut(&mut self) -> &mut SignInState {
        &mut self.state
    }

    pub fn stage(&self) -> SignInStage {
        self.state.stage()
    }

    pub fn set_stage(&mut self, stage: SignInStage, cx: &mut Context<Self>) {
        self.state.set_stage(stage);
        cx.notify();
    }

    pub fn resolve_accounts(
        &mut self,
        accounts: Vec<Account>,
        last_active_slug: Option<&str>,
        deep_link_slug: Option<&str>,
        cx: &mut Context<Self>,
    ) -> AccountResolution {
        let resolution = self
            .state
            .resolve_accounts(accounts, last_active_slug, deep_link_slug);
        cx.notify();
        resolution
    }

    pub fn enter_session_expired(
        &mut self,
        identity_email: Option<String>,
        cx: &mut Context<Self>,
    ) {
        self.state.enter_session_expired(identity_email);
        cx.notify();
    }

    pub fn trigger_open_edit_server(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        if self.state.open_edit_server() {
            let draft = self.state.server_draft().to_string();
            self.server_input.update(cx, |input, cx| {
                input.set_value(draft, window, cx);
            });
            cx.notify();
        }
    }

    pub fn trigger_submit_server(
        &mut self,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> Result<ValidatedServer, AuthError> {
        let current_value = self.server_input.read(cx).value().to_string();
        let candidate = if current_value.trim().is_empty() && !self.state.server_draft().is_empty()
        {
            self.state.server_draft().to_string()
        } else {
            current_value
        };

        let result = self.state.submit_server(&candidate).cloned();
        if let Ok(validated) = &result {
            let normalized = validated.origin.clone();
            self.server_input.update(cx, |input, cx| {
                input.set_value(normalized, window, cx);
            });
            cx.emit(SignInViewEvent::ServerChanged(validated.clone()));
        }
        cx.notify();
        result
    }

    pub fn trigger_cancel_edit_server(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        if self.state.cancel_edit_server() {
            let draft = self.state.server_draft().to_string();
            self.server_input.update(cx, |input, cx| {
                input.set_value(draft, window, cx);
            });
            cx.notify();
        }
    }

    pub fn trigger_sign_in(&mut self, cx: &mut Context<Self>) {
        if let Ok(attempt) = self.state.begin_sign_in()
            && let Some(server) = self.state.server().cloned()
        {
            cx.emit(SignInViewEvent::BeginSignIn { server, attempt });
        }
        cx.notify();
    }

    pub fn trigger_reopen_browser(&mut self, cx: &mut Context<Self>) {
        if let Ok(attempt) = self.state.reopen_browser()
            && let Some(server) = self.state.server().cloned()
        {
            cx.emit(SignInViewEvent::ReopenBrowser { server, attempt });
        }
        cx.notify();
    }

    pub fn trigger_cancel_sign_in(&mut self, cx: &mut Context<Self>) {
        self.state.cancel_sign_in();
        cx.emit(SignInViewEvent::CancelSignIn);
        cx.notify();
    }

    pub fn trigger_confirm_selected(&mut self, cx: &mut Context<Self>) -> Option<Account> {
        let selected = self.state.confirm_selected()?;
        cx.emit(SignInViewEvent::AccountSelected(selected.clone()));
        cx.notify();
        Some(selected)
    }

    pub fn trigger_sign_out(&mut self, cx: &mut Context<Self>) {
        self.state.sign_out();
        cx.emit(SignInViewEvent::SignOut);
        cx.notify();
    }

    fn handle_key_down(
        &mut self,
        event: &KeyDownEvent,
        _window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        match self.state.stage() {
            SignInStage::ChooseAccount => match event.keystroke.key.as_str() {
                "down" | "j" => {
                    self.state.select_next();
                    cx.notify();
                }
                "up" | "k" => {
                    self.state.select_prev();
                    cx.notify();
                }
                "enter" => {
                    let _ = self.trigger_confirm_selected(cx);
                }
                _ => {}
            },
            SignInStage::WaitingForBrowser if event.keystroke.key.as_str() == "escape" => {
                self.trigger_cancel_sign_in(cx);
            }
            _ => {}
        }
    }

    fn render_stage_header(
        &self,
        lamp_state: StatusLampState,
        lamp_label: &str,
        colors: &GoodbaseColors,
    ) -> Div {
        div()
            .flex()
            .flex_row()
            .items_center()
            .justify_between()
            .w_full()
            .child(brand_mark(&self.brand.mark, &self.brand.name, colors))
            .child(status_lamp(lamp_state, lamp_label, colors))
    }

    fn render_server_line(&self, colors: &GoodbaseColors) -> Div {
        let server_label = self
            .state
            .server()
            .map(|server| server.origin.as_str())
            .unwrap_or("Not configured");

        div()
            .flex()
            .flex_row()
            .items_center()
            .justify_between()
            .w_full()
            .px(px(10.0))
            .py(px(8.0))
            .rounded(CompactMetrics::BUTTON_RADIUS)
            .bg(colors.base_200)
            .border(CompactMetrics::HAIRLINE_BORDER)
            .border_color(colors.line)
            .child(
                div()
                    .font_family(FONT_MONO)
                    .text_size(CompactMetrics::UPPERCASE_LABEL)
                    .font_weight(FontWeight::SEMIBOLD)
                    .text_color(colors.text_muted)
                    .child("SERVER"),
            )
            .child(
                div()
                    .font_family(FONT_MONO)
                    .text_size(CompactMetrics::MONO_METADATA)
                    .text_color(colors.base_content)
                    .child(server_label.to_string()),
            )
    }

    fn render_welcome(&self, colors: &GoodbaseColors, cx: &mut Context<Self>) -> Div {
        let can_change_server = self.state.can_change_server();

        div()
            .flex()
            .flex_col()
            .gap(px(14.0))
            .w_full()
            .child(self.render_stage_header(StatusLampState::Idle, "Ready", colors))
            .child(
                div()
                    .font_family(FONT_SANS)
                    .text_size(CompactMetrics::BODY_TEXT)
                    .text_color(colors.text_muted)
                    .child("Sign in through your browser to connect this desktop workspace."),
            )
            .child(self.render_server_line(colors))
            .when_some(self.state.error(), |el, detail| {
                el.child(error_panel("Sign-in error", detail, colors))
            })
            .child(
                div()
                    .flex()
                    .flex_row()
                    .items_center()
                    .gap(px(8.0))
                    .child(
                        Button::new("sign-in-browser")
                            .primary()
                            .label("Sign in with browser")
                            .on_click(cx.listener(|this, _event: &ClickEvent, _window, cx| {
                                this.trigger_sign_in(cx);
                            })),
                    )
                    .when(can_change_server, |el| {
                        el.child(
                            Button::new("change-server")
                                .ghost()
                                .label("Change server")
                                .on_click(cx.listener(|this, _event: &ClickEvent, window, cx| {
                                    this.trigger_open_edit_server(window, cx);
                                })),
                        )
                    }),
            )
    }

    fn render_edit_server(&self, colors: &GoodbaseColors, cx: &mut Context<Self>) -> Div {
        let can_cancel = self.state.server().is_some();

        div()
            .flex()
            .flex_col()
            .gap(px(14.0))
            .w_full()
            .child(self.render_stage_header(StatusLampState::Idle, "Server setup", colors))
            .child(
                div()
                    .flex()
                    .flex_col()
                    .gap(px(6.0))
                    .w_full()
                    .child(
                        div()
                            .font_family(FONT_MONO)
                            .text_size(CompactMetrics::UPPERCASE_LABEL)
                            .font_weight(FontWeight::SEMIBOLD)
                            .text_color(colors.text_muted)
                            .child("SERVER ADDRESS (HTTPS)"),
                    )
                    .child(Input::new(&self.server_input)),
            )
            .when_some(self.state.server_error(), |el, detail| {
                el.child(error_panel("Invalid server address", detail, colors))
            })
            .child(
                div()
                    .flex()
                    .flex_row()
                    .items_center()
                    .gap(px(8.0))
                    .child(
                        Button::new("save-server")
                            .primary()
                            .label("Continue")
                            .on_click(cx.listener(|this, _event: &ClickEvent, window, cx| {
                                let _ = this.trigger_submit_server(window, cx);
                            })),
                    )
                    .when(can_cancel, |el| {
                        el.child(
                            Button::new("cancel-server")
                                .ghost()
                                .label("Cancel")
                                .on_click(cx.listener(|this, _event: &ClickEvent, window, cx| {
                                    this.trigger_cancel_edit_server(window, cx);
                                })),
                        )
                    }),
            )
    }

    fn render_waiting_for_browser(&self, colors: &GoodbaseColors, cx: &mut Context<Self>) -> Div {
        let attempt_label = format!("ATTEMPT #{}", self.state.attempt().max(1));

        div()
            .flex()
            .flex_col()
            .gap(px(14.0))
            .w_full()
            .child(self.render_stage_header(
                StatusLampState::Warning,
                "Waiting for browser",
                colors,
            ))
            .child(self.render_server_line(colors))
            .child(
                div()
                    .flex()
                    .flex_col()
                    .gap(px(4.0))
                    .child(
                        div()
                            .font_family(FONT_MONO)
                            .text_size(CompactMetrics::UPPERCASE_LABEL)
                            .font_weight(FontWeight::SEMIBOLD)
                            .text_color(colors.text_muted)
                            .child(attempt_label),
                    )
                    .child(
                        div()
                            .font_family(FONT_SANS)
                            .text_size(CompactMetrics::BODY_TEXT)
                            .text_color(colors.base_content)
                            .child(
                                "Complete sign-in in your browser. This window continues automatically when authorization finishes.",
                            ),
                    ),
            )
            .child(
                div()
                    .flex()
                    .flex_row()
                    .items_center()
                    .gap(px(8.0))
                    .child(
                        Button::new("reopen-browser")
                            .outline()
                            .label("Reopen browser")
                            .on_click(cx.listener(|this, _event: &ClickEvent, _window, cx| {
                                this.trigger_reopen_browser(cx);
                            })),
                    )
                    .child(
                        Button::new("cancel-sign-in")
                            .ghost()
                            .label("Cancel")
                            .on_click(cx.listener(|this, _event: &ClickEvent, _window, cx| {
                                this.trigger_cancel_sign_in(cx);
                            })),
                    ),
            )
    }

    fn render_timed_out(&self, colors: &GoodbaseColors, cx: &mut Context<Self>) -> Div {
        div()
            .flex()
            .flex_col()
            .gap(px(14.0))
            .w_full()
            .child(self.render_stage_header(StatusLampState::Warning, "Timed out", colors))
            .child(error_panel(
                "Sign-in timed out",
                "The browser did not complete authorization before the timeout elapsed. Open the browser again to retry.",
                colors,
            ))
            .child(
                div()
                    .flex()
                    .flex_row()
                    .items_center()
                    .gap(px(8.0))
                    .child(
                        Button::new("retry-timed-out")
                            .primary()
                            .label("Reopen browser")
                            .on_click(cx.listener(|this, _event: &ClickEvent, _window, cx| {
                                this.trigger_reopen_browser(cx);
                            })),
                    )
                    .child(
                        Button::new("cancel-timed-out")
                            .ghost()
                            .label("Cancel")
                            .on_click(cx.listener(|this, _event: &ClickEvent, _window, cx| {
                                this.trigger_cancel_sign_in(cx);
                            })),
                    ),
            )
    }

    fn render_choose_account(&self, colors: &GoodbaseColors, cx: &mut Context<Self>) -> Div {
        let selected_index = self.state.selected_account_index();
        let mut list = div().flex().flex_col().gap(px(6.0)).w_full();

        for (index, account) in self.state.accounts().iter().enumerate() {
            let is_selected = index == selected_index;
            let initials = account_initials(account);
            let role = account_role_label(account);
            let tile = account_tile(&initials, &account.name, role, colors)
                .when(is_selected, |el| el.border_color(colors.primary));

            list = list.child(
                div()
                    .id(("sign-in-account-row", index))
                    .w_full()
                    .cursor_pointer()
                    .on_click(cx.listener(move |this, _event: &ClickEvent, _window, cx| {
                        this.state.select_index(index);
                        let _ = this.trigger_confirm_selected(cx);
                    }))
                    .child(tile),
            );
        }

        div()
            .flex()
            .flex_col()
            .gap(px(14.0))
            .w_full()
            .child(self.render_stage_header(StatusLampState::Connected, "Choose account", colors))
            .child(
                div()
                    .flex()
                    .flex_row()
                    .items_center()
                    .justify_between()
                    .w_full()
                    .child(
                        div()
                            .font_family(FONT_MONO)
                            .text_size(CompactMetrics::UPPERCASE_LABEL)
                            .font_weight(FontWeight::SEMIBOLD)
                            .text_color(colors.text_muted)
                            .child("ACCOUNTS"),
                    )
                    .child(
                        div()
                            .font_family(FONT_MONO)
                            .text_size(CompactMetrics::UPPERCASE_LABEL)
                            .text_color(colors.text_muted)
                            .child("UP/DOWN SELECT · ENTER OPEN"),
                    ),
            )
            .child(list)
            .child(
                div()
                    .flex()
                    .flex_row()
                    .items_center()
                    .gap(px(8.0))
                    .child(
                        Button::new("open-selected-account")
                            .primary()
                            .label("Open account")
                            .on_click(cx.listener(|this, _event: &ClickEvent, _window, cx| {
                                let _ = this.trigger_confirm_selected(cx);
                            })),
                    )
                    .child(
                        Button::new("sign-out-chooser")
                            .ghost()
                            .label("Sign out")
                            .on_click(cx.listener(|this, _event: &ClickEvent, _window, cx| {
                                this.trigger_sign_out(cx);
                            })),
                    ),
            )
    }

    fn render_no_accounts(&self, colors: &GoodbaseColors, cx: &mut Context<Self>) -> Div {
        div()
            .flex()
            .flex_col()
            .gap(px(14.0))
            .w_full()
            .child(self.render_stage_header(StatusLampState::Idle, "No accounts", colors))
            .child(empty_state(
                "No accessible accounts",
                "This user does not have access to any accounts on this server yet. Accept an invite or create an account in the browser, then check again.",
                colors,
            ))
            .child(
                div()
                    .flex()
                    .flex_row()
                    .items_center()
                    .gap(px(8.0))
                    .child(
                        Button::new("check-accounts-again")
                            .primary()
                            .label("Check again")
                            .on_click(cx.listener(|_this, _event: &ClickEvent, _window, cx| {
                                cx.emit(SignInViewEvent::RecheckAccounts);
                            })),
                    )
                    .child(
                        Button::new("sign-out-no-accounts")
                            .ghost()
                            .label("Sign out")
                            .on_click(cx.listener(|this, _event: &ClickEvent, _window, cx| {
                                this.trigger_sign_out(cx);
                            })),
                    ),
            )
    }

    fn render_session_expired(&self, colors: &GoodbaseColors, cx: &mut Context<Self>) -> Div {
        let detail = match (
            self.state.session_lock().identity_email(),
            self.state.session_lock().reason(),
        ) {
            (Some(email), Some(reason)) => format!(
                "Protected content is hidden for {email}. {reason} Sign in again to reconnect."
            ),
            (Some(email), None) => format!(
                "Protected content is hidden for {email} until you sign in again to reconnect."
            ),
            (None, Some(reason)) => {
                format!("Protected content is hidden. {reason} Sign in again to reconnect.")
            }
            (None, None) => {
                "Protected content is hidden until you sign in again to reconnect.".to_string()
            }
        };

        div()
            .flex()
            .flex_col()
            .gap(px(14.0))
            .w_full()
            .child(self.render_stage_header(StatusLampState::Warning, "Session expired", colors))
            .child(error_panel("Session expired", &detail, colors))
            .child(
                div()
                    .flex()
                    .flex_row()
                    .items_center()
                    .gap(px(8.0))
                    .child(
                        Button::new("reconnect-session")
                            .primary()
                            .label("Sign in again")
                            .on_click(cx.listener(|this, _event: &ClickEvent, _window, cx| {
                                this.trigger_sign_in(cx);
                            })),
                    )
                    .child(
                        Button::new("sign-out-expired")
                            .danger()
                            .label("Sign out")
                            .on_click(cx.listener(|this, _event: &ClickEvent, _window, cx| {
                                this.trigger_sign_out(cx);
                            })),
                    ),
            )
    }

    fn render_offline(&self, colors: &GoodbaseColors, cx: &mut Context<Self>) -> Div {
        let detail = self.state.error().unwrap_or(
            "Unable to reach the Goodbase server. Check your network connection and retry.",
        );
        let can_change_server = self.state.can_change_server();

        div()
            .flex()
            .flex_col()
            .gap(px(14.0))
            .w_full()
            .child(self.render_stage_header(StatusLampState::Warning, "Offline", colors))
            .child(self.render_server_line(colors))
            .child(error_panel("Cannot reach server", detail, colors))
            .child(
                div()
                    .flex()
                    .flex_row()
                    .items_center()
                    .gap(px(8.0))
                    .child(
                        Button::new("retry-offline")
                            .primary()
                            .label("Retry")
                            .on_click(cx.listener(|this, _event: &ClickEvent, _window, cx| {
                                this.state.retry_from_offline();
                                cx.emit(SignInViewEvent::RetryConnection);
                                cx.notify();
                            })),
                    )
                    .when(can_change_server, |el| {
                        el.child(
                            Button::new("change-server-offline")
                                .ghost()
                                .label("Change server")
                                .on_click(cx.listener(|this, _event: &ClickEvent, window, cx| {
                                    this.trigger_open_edit_server(window, cx);
                                })),
                        )
                    }),
            )
    }
}

impl Render for SignInView {
    fn render(&mut self, _window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let colors = GoodbaseColors::for_app(cx);
        let body = match self.state.stage() {
            SignInStage::Welcome => self.render_welcome(&colors, cx),
            SignInStage::EditServer => self.render_edit_server(&colors, cx),
            SignInStage::WaitingForBrowser => self.render_waiting_for_browser(&colors, cx),
            SignInStage::TimedOut => self.render_timed_out(&colors, cx),
            SignInStage::ChooseAccount => self.render_choose_account(&colors, cx),
            SignInStage::NoAccounts => self.render_no_accounts(&colors, cx),
            SignInStage::SessionExpired => self.render_session_expired(&colors, cx),
            SignInStage::Offline => self.render_offline(&colors, cx),
        };

        div()
            .id("goodbase-sign-in-root")
            .track_focus(&self.focus_handle)
            .on_key_down(cx.listener(Self::handle_key_down))
            .flex()
            .flex_col()
            .items_center()
            .justify_center()
            .w_full()
            .h_full()
            .p(px(24.0))
            .bg(colors.base_100)
            .child(
                div()
                    .flex()
                    .flex_col()
                    .w_full()
                    .max_w(px(420.0))
                    .p(px(20.0))
                    .rounded(CompactMetrics::PANEL_RADIUS)
                    .bg(colors.base_100)
                    .border(CompactMetrics::HAIRLINE_BORDER)
                    .border_color(colors.line)
                    .child(body),
            )
    }
}
