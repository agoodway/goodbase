//! Account-scoped plugin browser. Product configure hooks install their own
//! PluginRegistry over the empty starter registry. Only factories are shared.
use std::{collections::HashMap, rc::Rc};

use crate::prelude::*;
use gpui_kit::component::{
    Disableable as _, IconName, Sizable as _,
    button::Button,
    input::{Input, InputState},
};
use gpui_kit::{
    AnyView, App, AppContext as _, Context, Entity, InteractiveElement as _, IntoElement,
    ParentElement as _, Render, StatefulInteractiveElement as _, Styled as _, Window, div,
};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

const INDEX: &str = "/api/v1/plugins";

#[derive(Clone, Debug, Eq, PartialEq, Hash, Serialize, Deserialize)]
pub struct PluginsRoute;
impl Route for PluginsRoute {
    const KEY: &'static str = "base.plugins";
}

#[derive(Deserialize)]
struct Discovery {
    data: Vec<Plugin>,
}
#[derive(Deserialize)]
struct Plugin {
    id: String,
    generation: String,
    pages: Vec<Page>,
    operations: Vec<Operation>,
    reads: Vec<String>,
    actions: Vec<String>,
}

#[derive(Clone, Deserialize)]
struct Page {
    key: String,
    label: String,
    read: String,
    actions: Vec<String>,
}

#[derive(Clone, Deserialize)]
struct Operation {
    id: String,
    kind: String,
    input: Value,
}

impl Plugin {
    fn filter(&mut self, writable: bool) {
        self.operations.retain(|op| match op.kind.as_str() {
            "read" => self.reads.contains(&op.id),
            "write" => writable && self.actions.contains(&op.id),
            _ => false,
        });
        self.pages.retain_mut(|page| {
            page.actions.retain(|id| {
                self.operations
                    .iter()
                    .any(|op| op.kind == "write" && op.id == *id)
            });
            self.operations
                .iter()
                .any(|op| op.kind == "read" && op.id == page.read)
        });
    }
}

/// The active binding and permitted operations passed to a compiled view.
pub struct Destination {
    pub plugin: String,
    pub page: String,
    pub generation: String,
    pub read: String,
    pub actions: Vec<String>,
}

type Factory =
    Box<dyn Fn(Destination, AccountContext, ShellContext, &mut Window, &mut App) -> AnyView>;
type Key = (String, String);

#[derive(Default)]
pub struct PluginRegistry {
    factories: HashMap<Key, Factory>,
}

impl PluginRegistry {
    pub fn register<V: Render + 'static>(
        &mut self,
        plugin: &str,
        page: &str,
        factory: impl Fn(Destination, AccountContext, ShellContext, &mut Window, &mut App) -> Entity<V>
        + 'static,
    ) -> Result<(), &'static str> {
        let std::collections::hash_map::Entry::Vacant(slot) =
            self.factories.entry((plugin.into(), page.into()))
        else {
            return Err("duplicate plugin destination");
        };
        slot.insert(Box::new(move |page, account, shell, window, cx| {
            factory(page, account, shell, window, cx).into()
        }));
        Ok(())
    }

    pub fn install(self, app: &mut DesktopApp) {
        let registry = Rc::new(self);
        app.screen(
            Screen::<PluginsRoute>::new(move |_, account, shell, _, cx| {
                cx.new(|cx| PluginsView::new(account, shell, registry.clone(), cx))
            })
            .title("Plugins")
            .sidebar("Plugins", IconName::Globe)
            .section("Workspace")
            .order(40)
            .scope("api:read"),
        );
    }
}

struct PluginsView {
    account: AccountContext,
    shell: ShellContext,
    registry: Rc<PluginRegistry>,
    subscription: u64,
    discovery: Option<gpui_kit::Task<()>>,
    version: u64,
    plugins: Vec<Plugin>,
    selection: Option<Key>,
    native: Option<AnyView>,
    operation: Option<Entity<OperationView>>,
    message: Option<String>,
}

impl Drop for PluginsView {
    fn drop(&mut self) {
        self.account.unsubscribe_access(self.subscription);
    }
}

impl PluginsView {
    fn new(
        account: AccountContext,
        shell: ShellContext,
        registry: Rc<PluginRegistry>,
        cx: &mut Context<Self>,
    ) -> Self {
        let (tx, mut rx) = tokio::sync::watch::channel(());
        let subscription = account.subscribe_access(move |_| {
            let _ = tx.send(());
        });
        cx.spawn(async move |this, cx| {
            while rx.changed().await.is_ok() {
                if this
                    .update(cx, |view, cx| {
                        if view.version != view.account.access_version() {
                            view.discover(None, cx);
                        }
                    })
                    .is_err()
                {
                    break;
                }
            }
        })
        .detach();
        let mut view = Self {
            account,
            shell,
            registry,
            subscription,
            discovery: None,
            version: 0,
            plugins: vec![],
            selection: None,
            native: None,
            operation: None,
            message: None,
        };
        view.discover(None, cx);
        view
    }

    fn discover(&mut self, selection: Option<Key>, cx: &mut Context<Self>) {
        self.discovery = None;
        self.plugins.clear();
        self.native = None;
        self.operation = None;
        self.selection = selection;
        self.version = self.account.access_version();
        cx.notify();
        if !self.account.has_scope("api:read") {
            self.message = Some("Plugin access requires api:read.".into());
            return;
        }
        self.message = Some("Loading plugins…".into());
        let client = self.account.client().clone();
        let version = self.version;
        self.discovery = Some(cx.spawn(async move |this, cx| {
            let result = cx
                .background_executor()
                .spawn(async move { client.get_json::<Discovery>(INDEX).await })
                .await;
            let _ = this.update(cx, |view, cx| {
                if version != view.account.access_version() {
                    return;
                }
                view.message = match result {
                    Ok(mut discovery) => {
                        for plugin in &mut discovery.data {
                            plugin.filter(view.account.has_scope("api:write"));
                        }
                        discovery.data.retain(|p| !p.operations.is_empty());
                        view.plugins = discovery.data;
                        view.plugins
                            .is_empty()
                            .then(|| "No plugins available.".into())
                    }
                    Err(_) => Some("Could not load plugins. Try refreshing.".into()),
                };
                cx.notify();
            });
        }));
    }
}

impl Render for PluginsView {
    fn render(&mut self, window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let mut body = div()
            .id("plugins")
            .size_full()
            .overflow_y_scroll()
            .flex()
            .flex_col()
            .gap_3()
            .p_4();
        if self.version != self.account.access_version() {
            self.discover(None, cx);
        }
        body = body.child(
            Button::new("plugins-refresh")
                .small()
                .label(if self.selection.is_some() {
                    "All plugins"
                } else {
                    "Refresh"
                })
                .on_click(cx.listener(|this, _, _, cx| this.discover(None, cx))),
        );
        if let Some(message) = &self.message {
            return body.child(message.clone());
        }
        if let Some(key) = &self.selection {
            let Some((plugin, page)) = self.plugins.iter().find(|p| p.id == key.0).and_then(|p| {
                p.pages
                    .iter()
                    .find(|page| page.key == key.1)
                    .map(|page| (p, page))
            }) else {
                return body.child("This page is no longer available.");
            };
            body = body.child(format!("{} / {}", plugin.id, page.label));
            if let Some(factory) = self.registry.factories.get(key) {
                let native = self.native.get_or_insert_with(|| {
                    factory(
                        Destination {
                            plugin: plugin.id.clone(),
                            page: page.key.clone(),
                            generation: plugin.generation.clone(),
                            read: page.read.clone(),
                            actions: page.actions.clone(),
                        },
                        self.account.clone(),
                        self.shell.clone(),
                        window,
                        cx,
                    )
                });
                return body.child(native.clone());
            }
            if self.operation.is_none()
                && let Some(read) = plugin.operations.iter().find(|op| op.id == page.read)
            {
                self.operation = Some(OperationView::open(&self.account, plugin, read, window, cx));
            }
        }
        for plugin in &self.plugins {
            let page = if let Some(key) = &self.selection {
                if key.0 != plugin.id {
                    continue;
                }
                plugin.pages.iter().find(|p| p.key == key.1)
            } else {
                body = body.child(plugin.id.clone());
                for page in &plugin.pages {
                    let key = (plugin.id.clone(), page.key.clone());
                    body = body.child(
                        Button::new(format!("page-{}-{}", plugin.id, page.key))
                            .small()
                            .label(page.label.clone())
                            .on_click(cx.listener(move |this, _, _, cx| {
                                this.discover(Some(key.clone()), cx)
                            })),
                    );
                }
                None
            };
            for op in &plugin.operations {
                if page.is_some_and(|p| op.id != p.read && !p.actions.contains(&op.id)) {
                    continue;
                }
                let id = plugin.id.clone();
                let operation = op.id.clone();
                body = body.child(
                    Button::new(format!("op-{id}-{}", op.id))
                        .small()
                        .label(format!("{} / {}", op.kind, op.id))
                        .on_click(cx.listener(move |this, _, window, cx| {
                            if this.version != this.account.access_version() {
                                return;
                            }
                            if let Some(plugin) = this.plugins.iter().find(|p| p.id == id)
                                && let Some(op) =
                                    plugin.operations.iter().find(|op| op.id == operation)
                            {
                                this.operation = Some(OperationView::open(
                                    &this.account,
                                    plugin,
                                    op,
                                    window,
                                    cx,
                                ));
                            }
                            cx.notify();
                        })),
                );
            }
        }
        body.children(self.operation.clone())
    }
}

struct OperationView {
    account: AccountContext,
    version: u64,
    plugin: String,
    generation: String,
    op: Operation,
    input: Entity<InputState>,
    busy: bool,
    output: String,
}

fn encode(value: &str) -> String {
    use std::fmt::Write as _;
    let mut encoded = String::new();
    for byte in value.bytes() {
        if byte.is_ascii_alphanumeric() || b"-_.~".contains(&byte) {
            encoded.push(byte as char);
        } else {
            write!(encoded, "%{byte:02X}").unwrap();
        }
    }
    encoded
}

impl OperationView {
    fn open(
        account: &AccountContext,
        plugin: &Plugin,
        op: &Operation,
        window: &mut Window,
        cx: &mut App,
    ) -> Entity<Self> {
        cx.new(|cx| Self {
            account: account.clone(),
            version: account.access_version(),
            plugin: plugin.id.clone(),
            generation: plugin.generation.clone(),
            op: op.clone(),
            input: cx.new(|cx| InputState::new(window, cx).default_value("{}")),
            busy: false,
            output: String::new(),
        })
    }

    fn run(&mut self, cx: &mut Context<Self>) {
        if self.busy || self.account.access_version() != self.version {
            return;
        }
        let Ok(input) =
            serde_json::from_str::<serde_json::Map<String, Value>>(&self.input.read(cx).value())
        else {
            self.output = "Enter a JSON object.".into();
            cx.notify();
            return;
        };
        let write = self.op.kind == "write";
        let plugin = encode(&self.plugin);
        let operation = encode(&self.op.id);
        let generation = self.generation.clone();
        let client = self.account.client().clone();
        self.busy = true;
        self.output.clear();
        cx.notify();
        cx.spawn(async move |this, cx| {
            let result = cx
                .background_executor()
                .spawn(async move {
                    let response: Value = if write {
                        client
                            .post_json(
                                &format!("{INDEX}/{plugin}/actions/{operation}"),
                                &json!({"generation":generation,"input":input}),
                            )
                            .await?
                    } else {
                        let mut path = format!("{INDEX}/{plugin}/reads/{operation}");
                        for (i, (key, value)) in input.into_iter().enumerate() {
                            path.push(if i == 0 { '?' } else { '&' });
                            let value = match value {
                                Value::String(s) => s,
                                other => other.to_string(),
                            };
                            path.push_str(&format!("{}={}", encode(&key), encode(&value)));
                        }
                        client.get_json(&path).await?
                    };
                    Ok::<_, goodbase_client::ApiError>((response, generation))
                })
                .await;
            let _ = this.update(cx, |view, cx| {
                view.busy = false;
                view.output = match result {
                    Ok((response, generation)) if response["generation"] == generation => {
                        serde_json::to_string_pretty(&response["data"]).unwrap()
                    }
                    _ => "Operation unavailable or input invalid. Refresh plugins before retrying."
                        .into(),
                };
                cx.notify();
            });
        })
        .detach();
    }
}

impl Render for OperationView {
    fn render(&mut self, _: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        div()
            .flex()
            .flex_col()
            .gap_2()
            .child(format!(
                "{} / {} · JSON input {}",
                self.plugin, self.op.id, self.op.input
            ))
            .child(Input::new(&self.input))
            .child(
                Button::new("run-operation")
                    .small()
                    .disabled(self.busy)
                    .label(if self.busy { "Running…" } else { "Run" })
                    .on_click(cx.listener(|this, _, _, cx| this.run(cx))),
            )
            .child(self.output.clone())
    }
}
#[cfg(test)]
mod plugin_consumer_tests;
