use super::*;
use crate::testing::TestDesktop;
use crate::ui::{ThemePreference, apply_theme};
use goodbase_client::HttpMethod;
use gpui_kit::{TestAppContext, component::Root};
use std::cell::RefCell;

const INCLUDED: &str = include_str!("../../tests/fixtures/included-pages.json");
const EXCLUDED: &str = include_str!("../../tests/fixtures/excluded-pages.json");

struct Overview;
impl Render for Overview {
    fn render(&mut self, _: &mut Window, _: &mut Context<Self>) -> impl IntoElement {
        div().child("Compiled overview")
    }
}

fn configure(app: &mut DesktopApp, mounts: Rc<RefCell<Vec<String>>>) {
    let mut registry = PluginRegistry::default();
    registry
        .register("acme.native", "overview", move |page, account, _, _, cx| {
            assert_eq!(page.read, "read");
            mounts.borrow_mut().push(account.account().slug.clone());
            cx.new(|_| Overview)
        })
        .unwrap();
    assert!(
        registry
            .register("acme.native", "overview", |_, _, _, _, cx| cx
                .new(|_| Overview))
            .is_err()
    );
    registry.install(app);
}

#[gpui_kit::test]
fn compiled_destination_requires_current_account_discovery(cx: &mut TestAppContext) {
    cx.update(|cx| {
        gpui_kit::init(cx);
        apply_theme(ThemePreference::Light, None, cx);
    });
    let mounts = Rc::new(RefCell::new(Vec::new()));
    let mut app = DesktopApp::new();
    configure(&mut app, mounts.clone());
    let desktop = TestDesktop::new(app);
    let mut disabled: Value = serde_json::from_str(INCLUDED).unwrap();
    disabled["data"][0]["operations"] = json!([]);
    for (slug, response, expected) in [
        ("alpha", serde_json::from_str(INCLUDED).unwrap(), true),
        ("beta", serde_json::from_str(EXCLUDED).unwrap(), false),
        ("gamma", disabled, false),
    ] {
        desktop
            .transport()
            .stub_json(HttpMethod::Get, INDEX, response);
        let (account, shell) = desktop.account_context(slug, [], ["api:read".into()]);
        let factory = desktop.app().screens()[PluginsRoute::KEY]
            .factory
            .as_ref()
            .unwrap();
        let mut slot = None;
        let (_, visual) = cx.add_window_view(|window, cx| {
            let view = factory(Value::Null, account.clone(), shell, window, cx)
                .unwrap()
                .downcast::<PluginsView>()
                .ok()
                .unwrap();
            slot = Some(view.clone());
            Root::new(view, window, cx)
        });
        let view = slot.unwrap();
        visual.run_until_parked();
        visual.update(|_, cx| {
            view.update(cx, |view, cx| {
                view.discover(Some(("acme.native".into(), "overview".into())), cx)
            })
        });
        visual.run_until_parked();
        visual.update(|window, cx| window.draw(cx).clear(cx));
        assert_eq!(visual.read(|cx| view.read(cx).native.is_some()), expected);
        account.update_access(false, [], []);
        visual.update(|window, cx| window.draw(cx).clear(cx));
        assert!(visual.read(|cx| view.read(cx).native.is_none()));
    }
    assert_eq!(&*mounts.borrow(), &["alpha"]);
}

#[gpui_kit::test]
fn missing_module_opens_declarative_read_and_rechecks_access(cx: &mut TestAppContext) {
    cx.update(|cx| {
        gpui_kit::init(cx);
        apply_theme(ThemePreference::Dark, None, cx);
    });
    let mut app = DesktopApp::new();
    PluginRegistry::default().install(&mut app);
    let desktop = TestDesktop::new(app)
        .stub_json(
            HttpMethod::Get,
            INDEX,
            serde_json::from_str(INCLUDED).unwrap(),
        )
        .stub_json(
            HttpMethod::Get,
            "/api/v1/plugins/acme.native/reads/read",
            json!({"generation":"fixture-generation","data":{"count":42}}),
        );
    let (account, shell) = desktop.account_context("alpha", [], ["api:read".into()]);
    let factory = desktop.app().screens()[PluginsRoute::KEY]
        .factory
        .as_ref()
        .unwrap();
    let mut slot = None;
    let (_, visual) = cx.add_window_view(|window, cx| {
        let view = factory(Value::Null, account.clone(), shell, window, cx)
            .unwrap()
            .downcast::<PluginsView>()
            .ok()
            .unwrap();
        slot = Some(view.clone());
        Root::new(view, window, cx)
    });
    let view = slot.unwrap();
    visual.run_until_parked();
    visual.update(|_, cx| {
        view.update(cx, |v, cx| {
            v.discover(Some(("acme.native".into(), "overview".into())), cx)
        })
    });
    visual.run_until_parked();
    visual.update(|window, cx| window.draw(cx).clear(cx));
    let read = visual.read(|cx| view.read(cx).operation.clone().expect("declarative read"));
    visual.update(|_, cx| read.update(cx, |op, cx| op.run(cx)));
    visual.run_until_parked();
    assert!(visual.read(|cx| read.read(cx).output.contains("42")));
    desktop.transport().stub_json(
        HttpMethod::Get,
        INDEX,
        serde_json::from_str(EXCLUDED).unwrap(),
    );
    account.update_access(false, [], ["api:read".into()]);
    visual.run_until_parked();
    visual.read(|cx| {
        assert!(view.read(cx).plugins.is_empty());
        assert!(view.read(cx).operation.is_none());
    });
    let requests = desktop.transport().requests();
    visual.update(|_, cx| read.update(cx, |op, cx| op.run(cx)));
    visual.run_until_parked();
    assert_eq!(desktop.transport().requests().len(), requests.len());
    assert!(requests.iter().all(|req| {
        req.headers.iter().any(|(name, value)| {
            name.eq_ignore_ascii_case("x-goodbase-account") && value == "alpha"
        })
    }));
}

#[gpui_kit::test]
fn actions_require_write_scope_and_send_displayed_generation_once(cx: &mut TestAppContext) {
    cx.update(|cx| {
        gpui_kit::init(cx);
        apply_theme(ThemePreference::Light, None, cx);
    });
    let mut discovery: Discovery = serde_json::from_str(INCLUDED).unwrap();
    let plugin = &mut discovery.data[0];
    plugin.pages[0].actions = vec!["adjust".into(), "disabled".into()];
    plugin.actions = plugin.pages[0].actions.clone();
    plugin.operations.push(Operation {
        id: "adjust".into(),
        kind: "write".into(),
        input: json!({}),
    });
    plugin.filter(true);
    assert_eq!(plugin.pages[0].actions, ["adjust"]);
    let path = "/api/v1/plugins/acme.native/actions/adjust";
    let desktop =
        TestDesktop::new(DesktopApp::new()).stub_status(HttpMethod::Post, path, 409, "{}");
    let (account, _) =
        desktop.account_context("alpha", [], ["api:read".into(), "api:write".into()]);
    let mut slot = None;
    let (_, visual) = cx.add_window_view(|window, cx| {
        let view = OperationView::open(&account, plugin, &plugin.operations[1], window, cx);
        slot = Some(view.clone());
        Root::new(view, window, cx)
    });
    let action = slot.unwrap();
    visual.update(|_, cx| {
        action.update(cx, |op, cx| {
            op.run(cx);
            op.run(cx);
        })
    });
    visual.run_until_parked();
    let requests = desktop.transport().requests();
    assert_eq!(requests.len(), 1);
    assert_eq!(requests[0].path, path);
    assert_eq!(
        serde_json::from_slice::<Value>(requests[0].body.as_ref().unwrap()).unwrap(),
        json!({"generation":"fixture-generation","input":{}})
    );
    assert!(visual.read(|cx| action.read(cx).output.contains("Refresh")));
    plugin.filter(false);
    assert!(plugin.pages[0].actions.is_empty());
    assert_eq!(plugin.operations.len(), 1);
    plugin.reads.clear();
    plugin.filter(false);
    assert!(plugin.pages.is_empty());
}

#[gpui_kit::test]
fn read_discards_payload_when_response_generation_changes(cx: &mut TestAppContext) {
    cx.update(|cx| {
        gpui_kit::init(cx);
        apply_theme(ThemePreference::Light, None, cx);
    });
    let discovery: Discovery = serde_json::from_str(INCLUDED).unwrap();
    let plugin = &discovery.data[0];
    let path = "/api/v1/plugins/acme.native/reads/read";
    let desktop = TestDesktop::new(DesktopApp::new()).stub_json(
        HttpMethod::Get,
        path,
        json!({"generation":"newer-generation","data":{"count":99}}),
    );
    let (account, _) = desktop.account_context("alpha", [], ["api:read".into()]);
    let mut slot = None;
    let (_, visual) = cx.add_window_view(|window, cx| {
        let view = OperationView::open(&account, plugin, &plugin.operations[0], window, cx);
        slot = Some(view.clone());
        Root::new(view, window, cx)
    });
    let read = slot.unwrap();
    visual.update(|_, cx| read.update(cx, |op, cx| op.run(cx)));
    visual.run_until_parked();
    let output = visual.read(|cx| read.read(cx).output.clone());
    assert!(output.contains("Refresh"));
    assert!(!output.contains("99"));
}
