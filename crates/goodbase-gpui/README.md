# goodbase-gpui

Desktop app framework for Goodbase products, built on GPUI. It provides sign-in,
account windows, navigation, cached queries, realtime updates, the command palette,
deep links, OS notifications, and app updates.

Start from the [desktop template](https://github.com/agoodway/goodbase-desktop), which
includes the application entry point. Products configure `DesktopApp` and register
their own screens on it:

```rust
use goodbase_gpui::prelude::*;

fn configure(app: &mut DesktopApp) {
    app.brand("Widget Shop", "WS")
        .url_scheme("widget-shop")
        .server(ServerPolicy::fixed("https://app.example.com"))
        .layouts(LayoutPolicy::user_selectable(Layout::Standard));
}
```

Register a view with `app.screen(Screen::new(...))`, using a type that implements
`Route` to identify it. `goodbase_gpui::testing` has helpers for headless tests.

On Linux, install the native packages listed in Goodbase's
[orb setup script](https://github.com/agoodway/goodbase/blob/main/.agents/setup).
