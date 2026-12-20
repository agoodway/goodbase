//! Account-scoped developer onboarding contract and host lifecycle.

use std::any::Any;
use std::rc::Rc;
use std::sync::Arc;

use goodbase_client::{ApiError, BoxFuture};
use gpui_kit::component::button::{Button, ButtonVariants as _};
use gpui_kit::{
    AnyView, AppContext as _, ClickEvent, Context, Entity, EntityId, EventEmitter, FontWeight,
    IntoElement, ParentElement as _, Render, Styled as _, Subscription, Task, Window, div, px,
};

use crate::shell::AccountContext;
use crate::ui::{
    CompactMetrics, FONT_MONO, FONT_SANS, GoodbaseColors, StatusLampState, error_panel, status_lamp,
};
use crate::{DesktopApp, OnboardingRegistration};

/// Result returned by a product's onboarding `check(AccountContext)` function.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Onboarding {
    Ready,
    Required,
}

/// Event emitted by a product's onboarding view to rerun the onboarding check.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum OnboardingEvent {
    Recheck,
}

/// Current lifecycle stage of [`OnboardingHost`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum OnboardingStage {
    Checking,
    ShowingView,
    Ready,
    Error(String),
}

/// Events emitted by [`OnboardingHost`] to the enclosing window coordinator.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum OnboardingHostEvent {
    /// Onboarding is complete (or skipped when unregistered); enter the account
    /// shell and dispatch any preserved deep link.
    Ready { pending_deep_link: Option<String> },
}

type CheckFn =
    Arc<dyn Fn(AccountContext) -> BoxFuture<'static, Result<Onboarding, ApiError>> + Send + Sync>;

type MountViewFn =
    Rc<dyn Fn(AccountContext, &mut Window, &mut Context<OnboardingHost>) -> MountedOnboardingView>;

struct MountedOnboardingView {
    view: AnyView,
    entity_guard: Box<dyn Any>,
    _recheck_subscription: Option<Subscription>,
}

struct OnboardingBinding {
    check: CheckFn,
    mount: MountViewFn,
}

impl OnboardingBinding {
    fn from_registration(registration: &OnboardingRegistration) -> Self {
        let view_factory = Arc::clone(&registration.view);
        Self {
            check: Arc::clone(&registration.check),
            mount: Rc::new(move |account, window, cx| {
                let (view, entity_guard, recheck_subscription) = view_factory(account, window, cx);
                MountedOnboardingView {
                    view,
                    entity_guard,
                    _recheck_subscription: recheck_subscription,
                }
            }),
        }
    }

    fn from_registration_typed<V>(registration: &OnboardingRegistration) -> Self
    where
        V: Render + EventEmitter<OnboardingEvent> + 'static,
    {
        let view_factory = Arc::clone(&registration.view);
        Self {
            check: Arc::clone(&registration.check),
            mount: Rc::new(move |account, window, cx| {
                let (view, entity_guard, recheck_subscription) = view_factory(account, window, cx);
                let subscription = recheck_subscription.or_else(|| {
                    let entity = entity_guard
                        .downcast_ref::<Entity<V>>()
                        .cloned()
                        .or_else(|| view.clone().downcast::<V>().ok())?;
                    Some(
                        cx.subscribe_in(&entity, window, |host, _emitter, event, window, cx| {
                            match event {
                                OnboardingEvent::Recheck => host.recheck(window, cx),
                            }
                        }),
                    )
                });
                MountedOnboardingView {
                    view,
                    entity_guard,
                    _recheck_subscription: subscription,
                }
            }),
        }
    }

    fn typed<V, C, F>(check: C, view: F) -> Self
    where
        V: Render + EventEmitter<OnboardingEvent> + 'static,
        C: Fn(AccountContext) -> BoxFuture<'static, Result<Onboarding, ApiError>>
            + Send
            + Sync
            + 'static,
        F: Fn(AccountContext, &mut Window, &mut Context<V>) -> V + 'static,
    {
        let view_fn = Rc::new(view);
        Self {
            check: Arc::new(check),
            mount: Rc::new(move |account, window, cx| {
                let f = Rc::clone(&view_fn);
                let entity = cx.new(|cx| f(account, window, cx));
                let subscription = cx.subscribe_in(
                    &entity,
                    window,
                    |host, _emitter, event, window, cx| match event {
                        OnboardingEvent::Recheck => host.recheck(window, cx),
                    },
                );
                MountedOnboardingView {
                    view: entity.clone().into(),
                    entity_guard: Box::new(entity),
                    _recheck_subscription: Some(subscription),
                }
            }),
        }
    }
}

/// Account-scoped onboarding host view and controller.
///
/// Runs after account resolution and before opening the account shell. Preserves
/// any pending deep link across onboarding until `check()` returns
/// [`Onboarding::Ready`].
pub struct OnboardingHost {
    account: AccountContext,
    pending_deep_link: Option<String>,
    binding: Option<OnboardingBinding>,
    stage: OnboardingStage,
    rechecking: bool,
    ready_emitted: bool,
    check_generation: u64,
    mounted_view: Option<MountedOnboardingView>,
    _check_task: Option<Task<()>>,
}

impl EventEmitter<OnboardingHostEvent> for OnboardingHost {}

impl OnboardingHost {
    /// Creates an [`OnboardingHost`] from the application's optional
    /// [`OnboardingRegistration`].
    ///
    /// When no onboarding registration is configured on `app`, immediately enters
    /// [`OnboardingStage::Ready`] and emits [`OnboardingHostEvent::Ready`].
    pub fn new(
        app: &DesktopApp,
        account: AccountContext,
        pending_deep_link: Option<String>,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> Self {
        let binding = app
            .onboarding_registration()
            .map(OnboardingBinding::from_registration);
        Self::init(account, pending_deep_link, binding, window, cx)
    }

    /// Creates an [`OnboardingHost`] from `app`'s [`OnboardingRegistration`] and
    /// automatically subscribes to [`OnboardingEvent::Recheck`] on the product's
    /// concrete onboarding view `V`.
    pub fn new_typed<V>(
        app: &DesktopApp,
        account: AccountContext,
        pending_deep_link: Option<String>,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> Self
    where
        V: Render + EventEmitter<OnboardingEvent> + 'static,
    {
        let binding = app
            .onboarding_registration()
            .map(OnboardingBinding::from_registration_typed::<V>);
        Self::init(account, pending_deep_link, binding, window, cx)
    }

    /// Creates an [`OnboardingHost`] directly from a typed `check` function and
    /// product view factory, automatically wiring [`OnboardingEvent::Recheck`].
    pub fn with_typed<V, C, F>(
        account: AccountContext,
        pending_deep_link: Option<String>,
        check: C,
        view: F,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> Self
    where
        V: Render + EventEmitter<OnboardingEvent> + 'static,
        C: Fn(AccountContext) -> BoxFuture<'static, Result<Onboarding, ApiError>>
            + Send
            + Sync
            + 'static,
        F: Fn(AccountContext, &mut Window, &mut Context<V>) -> V + 'static,
    {
        let binding = Some(OnboardingBinding::typed(check, view));
        Self::init(account, pending_deep_link, binding, window, cx)
    }

    fn init(
        account: AccountContext,
        pending_deep_link: Option<String>,
        binding: Option<OnboardingBinding>,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> Self {
        let has_binding = binding.is_some();
        let mut host = Self {
            account,
            pending_deep_link,
            binding,
            stage: if has_binding {
                OnboardingStage::Checking
            } else {
                OnboardingStage::Ready
            },
            rechecking: false,
            ready_emitted: false,
            check_generation: 0,
            mounted_view: None,
            _check_task: None,
        };

        if has_binding {
            host.run_check(window, cx);
        } else {
            host.schedule_ready_emission(window, cx);
        }

        host
    }

    pub fn stage(&self) -> &OnboardingStage {
        &self.stage
    }

    pub fn is_ready(&self) -> bool {
        matches!(self.stage, OnboardingStage::Ready)
    }

    pub fn is_rechecking(&self) -> bool {
        self.rechecking
    }

    pub fn has_mounted_view(&self) -> bool {
        self.mounted_view.is_some()
    }

    /// Returns the [`EntityId`] of the currently mounted product onboarding view,
    /// if any.
    pub fn mounted_view_entity_id(&self) -> Option<EntityId> {
        self.mounted_view
            .as_ref()
            .map(|mounted| mounted.view.entity_id())
    }

    /// Downcasts the mounted product onboarding view handle to `Entity<V>`.
    pub fn mounted_view_entity<V: 'static>(&self) -> Option<Entity<V>> {
        self.mounted_view.as_ref().and_then(|mounted| {
            mounted
                .entity_guard
                .downcast_ref::<Entity<V>>()
                .cloned()
                .or_else(|| mounted.view.clone().downcast::<V>().ok())
        })
    }

    /// Returns any deep link preserved across onboarding for handoff once ready.
    pub fn pending_deep_link(&self) -> Option<&str> {
        self.pending_deep_link.as_deref()
    }

    /// Takes ownership of the preserved pending deep link.
    pub fn take_pending_deep_link(&mut self) -> Option<String> {
        self.pending_deep_link.take()
    }

    /// Attaches an [`OnboardingEvent::Recheck`] subscription to an already mounted
    /// onboarding view of concrete type `V`.
    pub fn subscribe_view<V>(&mut self, window: &Window, cx: &mut Context<Self>) -> bool
    where
        V: Render + EventEmitter<OnboardingEvent> + 'static,
    {
        let Some(entity) = self.mounted_view_entity::<V>() else {
            return false;
        };
        let subscription =
            cx.subscribe_in(
                &entity,
                window,
                |host, _emitter, event, window, cx| match event {
                    OnboardingEvent::Recheck => host.recheck(window, cx),
                },
            );
        if let Some(mounted) = self.mounted_view.as_mut() {
            mounted._recheck_subscription = Some(subscription);
            return true;
        }
        false
    }

    /// Reruns the product's `check()` function as the single source of truth
    /// while preserving any mounted onboarding view and its local state.
    pub fn recheck(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        if self.is_ready() {
            return;
        }
        self.run_check(window, cx);
    }

    /// Retries a failed onboarding check without discarding mounted view state.
    pub fn retry(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        if self.is_ready() {
            return;
        }
        self.run_check(window, cx);
    }

    fn schedule_ready_emission(&mut self, window: &Window, cx: &mut Context<Self>) {
        let task = cx.spawn_in(window, async move |this, cx| {
            let _ = cx.update(|_window, app| {
                if let Some(host) = this.upgrade() {
                    host.update(app, |host, cx| {
                        host.emit_ready_once(cx);
                    });
                }
            });
        });
        self._check_task = Some(task);
    }

    fn emit_ready_once(&mut self, cx: &mut Context<Self>) {
        if self.ready_emitted {
            return;
        }
        self.ready_emitted = true;
        cx.emit(OnboardingHostEvent::Ready {
            pending_deep_link: self.pending_deep_link.clone(),
        });
    }

    fn run_check(&mut self, window: &Window, cx: &mut Context<Self>) {
        let Some(binding) = self.binding.as_ref() else {
            self.stage = OnboardingStage::Ready;
            self.rechecking = false;
            self.emit_ready_once(cx);
            cx.notify();
            return;
        };

        self.check_generation = self.check_generation.saturating_add(1);
        let generation = self.check_generation;
        if self.mounted_view.is_some() {
            self.rechecking = true;
        } else {
            self.stage = OnboardingStage::Checking;
        }
        cx.notify();

        let check_future = (binding.check)(self.account.clone());
        let task = cx.spawn_in(window, async move |this, cx| {
            let result = check_future.await;
            let _ = cx.update(|window, app| {
                if let Some(host) = this.upgrade() {
                    host.update(app, |host, cx| {
                        host.apply_check_result(generation, result, window, cx);
                    });
                }
            });
        });
        self._check_task = Some(task);
    }

    fn apply_check_result(
        &mut self,
        generation: u64,
        result: Result<Onboarding, ApiError>,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        if generation != self.check_generation {
            return;
        }
        self.rechecking = false;

        match result {
            Ok(Onboarding::Ready) => {
                self.stage = OnboardingStage::Ready;
                self.emit_ready_once(cx);
            }
            Ok(Onboarding::Required) => {
                if self.mounted_view.is_none()
                    && let Some(binding) = self.binding.as_ref()
                {
                    let mount = Rc::clone(&binding.mount);
                    let account = self.account.clone();
                    let mounted = mount(account, window, cx);
                    self.mounted_view = Some(mounted);
                }
                self.stage = OnboardingStage::ShowingView;
            }
            Err(err) => {
                self.stage = OnboardingStage::Error(err.to_string());
            }
        }

        cx.notify();
    }
}

impl Render for OnboardingHost {
    fn render(&mut self, _window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let colors = GoodbaseColors::for_app(cx);
        let account_name = self.account.account().name.clone();

        match &self.stage {
            OnboardingStage::Checking => div()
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
                        .gap(px(10.0))
                        .w_full()
                        .max_w(px(420.0))
                        .p(px(20.0))
                        .rounded(CompactMetrics::PANEL_RADIUS)
                        .bg(colors.base_200)
                        .border(CompactMetrics::HAIRLINE_BORDER)
                        .border_color(colors.line)
                        .child(status_lamp(
                            StatusLampState::Idle,
                            "Checking account setup",
                            &colors,
                        ))
                        .child(
                            div()
                                .font_family(FONT_MONO)
                                .text_size(CompactMetrics::UPPERCASE_LABEL)
                                .font_weight(FontWeight::SEMIBOLD)
                                .text_color(colors.text_muted)
                                .child(format!("WORKSPACE // {}", account_name.to_uppercase())),
                        )
                        .child(
                            div()
                                .font_family(FONT_SANS)
                                .text_size(CompactMetrics::BODY_TEXT)
                                .text_color(colors.base_content)
                                .child("Verifying whether setup is required for this account."),
                        ),
                ),
            OnboardingStage::ShowingView => {
                let mut container = div()
                    .flex()
                    .flex_col()
                    .w_full()
                    .h_full()
                    .bg(colors.base_100);

                if self.rechecking {
                    container = container.child(
                        div()
                            .flex()
                            .flex_row()
                            .items_center()
                            .justify_between()
                            .w_full()
                            .px(px(12.0))
                            .bg(colors.base_200)
                            .border_b_1()
                            .border_color(colors.line)
                            .child(status_lamp(
                                StatusLampState::Idle,
                                "Checking setup status",
                                &colors,
                            )),
                    );
                }

                if let Some(mounted) = self.mounted_view.as_ref() {
                    container =
                        container.child(div().flex_1().w_full().child(mounted.view.clone()));
                }

                container
            }
            OnboardingStage::Error(detail) => {
                let error_block = div()
                    .flex()
                    .flex_col()
                    .gap(px(12.0))
                    .w_full()
                    .max_w(px(480.0))
                    .child(error_panel("Onboarding check failed", detail, &colors))
                    .child(
                        div().flex().flex_row().items_center().gap(px(8.0)).child(
                            Button::new("onboarding-retry")
                                .primary()
                                .label("Try again")
                                .on_click(cx.listener(|this, _event: &ClickEvent, window, cx| {
                                    this.retry(window, cx);
                                })),
                        ),
                    );

                if let Some(mounted) = self.mounted_view.as_ref() {
                    div()
                        .flex()
                        .flex_col()
                        .gap(px(12.0))
                        .w_full()
                        .h_full()
                        .p(px(16.0))
                        .bg(colors.base_100)
                        .child(error_block)
                        .child(div().flex_1().w_full().child(mounted.view.clone()))
                } else {
                    div()
                        .flex()
                        .flex_col()
                        .items_center()
                        .justify_center()
                        .w_full()
                        .h_full()
                        .p(px(24.0))
                        .bg(colors.base_100)
                        .child(error_block)
                }
            }
            OnboardingStage::Ready => div().w_full().h_full().bg(colors.base_100),
        }
    }
}
