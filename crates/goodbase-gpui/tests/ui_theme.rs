extern crate gpui_kit as gpui;

use goodbase_gpui::ui::{
    CompactMetrics, DM_SANS_TTF, FONT_MONO, FONT_SANS, GoodbaseColors, JETBRAINS_MONO_TTF,
    StatusLampState, ThemePreference, account_tile, apply_theme, brand_mark, empty_state,
    error_panel, oklch, status_lamp,
};
use gpui_kit::component::Root;
use gpui_kit::component::theme::Theme;
use gpui_kit::{
    AppContext as _, Context, Hsla, IntoElement, ParentElement as _, Render, Rgba, Styled as _,
    TestAppContext, Window, div, px,
};

fn srgb_to_linear(channel: f32) -> f32 {
    if channel <= 0.04045 {
        channel / 12.92
    } else {
        ((channel + 0.055) / 1.055).powf(2.4)
    }
}

fn relative_luminance(color: Hsla) -> f32 {
    let rgba = Rgba::from(color);
    0.2126 * srgb_to_linear(rgba.r)
        + 0.7152 * srgb_to_linear(rgba.g)
        + 0.0722 * srgb_to_linear(rgba.b)
}

fn contrast_ratio(a: Hsla, b: Hsla) -> f32 {
    let lum_a = relative_luminance(a);
    let lum_b = relative_luminance(b);
    let (light, dark) = if lum_a >= lum_b {
        (lum_a, lum_b)
    } else {
        (lum_b, lum_a)
    };
    (light + 0.05) / (dark + 0.05)
}

fn assert_close(actual: f32, expected: f32, tolerance: f32, label: &str) {
    assert!(
        (actual - expected).abs() <= tolerance,
        "{label}: expected {expected} +/- {tolerance}, got {actual}"
    );
}

#[test]
fn oklch_matches_known_srgb_reference_vectors() {
    let black = Rgba::from(oklch(0.0, 0.0, 0.0));
    assert_close(black.r, 0.0, 1e-4, "black.r");
    assert_close(black.g, 0.0, 1e-4, "black.g");
    assert_close(black.b, 0.0, 1e-4, "black.b");
    assert_close(black.a, 1.0, 1e-6, "black.a");

    let white = Rgba::from(oklch(1.0, 0.0, 0.0));
    assert_close(white.r, 1.0, 1e-4, "white.r");
    assert_close(white.g, 1.0, 1e-4, "white.g");
    assert_close(white.b, 1.0, 1e-4, "white.b");

    // Canonical CSS Color 4 OKLCH coordinates for sRGB #ff0000, #00ff00, #0000ff.
    let red_hsla = oklch(0.627_955_4, 0.257_683_3, 29.233_885);
    let red = Rgba::from(red_hsla);
    assert_close(red.r, 1.0, 1e-3, "red.r");
    assert_close(red.g, 0.0, 1e-3, "red.g");
    assert_close(red.b, 0.0, 1e-3, "red.b");

    let green_hsla = oklch(0.866_439_6, 0.294_827_2, 142.495_35);
    let green = Rgba::from(green_hsla);
    assert_close(green.r, 0.0, 1e-3, "green.r");
    assert_close(green.g, 1.0, 1e-3, "green.g");
    assert_close(green.b, 0.0, 1e-3, "green.b");
    assert_close(green_hsla.h, 1.0 / 3.0, 1e-2, "green.h");

    let blue_hsla = oklch(0.452_013_7, 0.313_214_4, 264.052_03);
    let blue = Rgba::from(blue_hsla);
    assert_close(blue.r, 0.0, 1e-3, "blue.r");
    assert_close(blue.g, 0.0, 1e-3, "blue.g");
    assert_close(blue.b, 1.0, 1e-3, "blue.b");
    assert_close(blue_hsla.h, 2.0 / 3.0, 1e-2, "blue.h");
}

#[test]
fn light_and_dark_palettes_preserve_contrast_and_primary_green_hue() {
    let light = GoodbaseColors::light();
    let dark = GoodbaseColors::dark();

    assert!(
        relative_luminance(light.base_100) > relative_luminance(dark.base_100),
        "light surface must be brighter than dark surface"
    );
    assert!(
        relative_luminance(light.base_100) > 0.85,
        "light base-100 should stay paper-bright"
    );
    assert!(
        relative_luminance(dark.base_100) < 0.02,
        "dark base-100 should stay terminal-dark"
    );

    assert!(
        contrast_ratio(light.base_content, light.base_100) >= 4.5,
        "light body text must meet WCAG AA"
    );
    assert!(
        contrast_ratio(light.text_muted, light.base_100) >= 4.5,
        "light muted text must meet WCAG AA"
    );
    assert!(
        contrast_ratio(dark.base_content, dark.base_100) >= 4.5,
        "dark body text must meet WCAG AA"
    );
    assert!(
        contrast_ratio(dark.text_muted, dark.base_100) >= 4.5,
        "dark muted text must meet WCAG AA"
    );

    // Both light and dark primaries are green (OKLCH hue 145 deg -> HSL ~120..130 deg).
    for (name, primary) in [("light", light.primary), ("dark", dark.primary)] {
        let rgb = Rgba::from(primary);
        assert!(
            rgb.g > rgb.r && rgb.g > rgb.b,
            "{name} primary should be green-dominant, got {rgb:?}"
        );
        let hue_deg = primary.h * 360.0;
        assert!(
            (110.0..=150.0).contains(&hue_deg),
            "{name} primary hue should be green (110..=150 deg), got {hue_deg}"
        );
    }

    assert_eq!(CompactMetrics::SIDEBAR_WIDTH, px(200.0));
    assert_eq!(CompactMetrics::TOP_BAR_HEIGHT, px(40.0));
    assert_eq!(CompactMetrics::STATUS_BAR_HEIGHT, px(26.0));
    assert_eq!(CompactMetrics::ROW_HEIGHT, px(30.0));
    assert_eq!(CompactMetrics::BUTTON_RADIUS, px(4.0));
    assert_eq!(CompactMetrics::PANEL_RADIUS, px(6.0));
    assert_eq!(CompactMetrics::INPUT_RADIUS, px(0.0));
    assert_eq!(CompactMetrics::HAIRLINE_BORDER, px(1.0));
    assert_eq!(CompactMetrics::BODY_TEXT, px(14.0));
    assert_eq!(CompactMetrics::MONO_METADATA, px(12.0));
    assert_eq!(CompactMetrics::UPPERCASE_LABEL, px(11.0));

    assert_eq!(&DM_SANS_TTF[..4], &[0x00, 0x01, 0x00, 0x00]);
    assert_eq!(&JETBRAINS_MONO_TTF[..4], &[0x00, 0x01, 0x00, 0x00]);
}

struct ThemeGalleryView;

impl Render for ThemeGalleryView {
    fn render(&mut self, _window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let colors = GoodbaseColors::for_app(cx);
        div()
            .flex()
            .flex_col()
            .gap(px(12.0))
            .p(px(16.0))
            .bg(colors.base_100)
            .child(brand_mark("GB", "Goodbase", &colors))
            .child(account_tile("AC", "Acme Corp", "Owner", &colors))
            .child(
                div()
                    .flex()
                    .flex_row()
                    .items_center()
                    .gap(px(8.0))
                    .child(status_lamp(
                        StatusLampState::Connected,
                        "Connected",
                        &colors,
                    ))
                    .child(status_lamp(
                        StatusLampState::Warning,
                        "Session expired",
                        &colors,
                    ))
                    .child(status_lamp(StatusLampState::Idle, "Idle", &colors)),
            )
            .child(empty_state(
                "No files yet",
                "Upload a file or sync a workspace to populate this account.",
                &colors,
            ))
            .child(error_panel(
                "Sync failed",
                "Could not reach the Goodbase API. Check your server URL and retry.",
                &colors,
            ))
    }
}

#[gpui_kit::test]
fn theme_and_shared_widgets_draw_cleanly_in_dark_and_light(cx: &mut TestAppContext) {
    cx.update(|cx| {
        gpui_kit::init(cx);
        apply_theme(ThemePreference::Dark, None, cx);

        let dark = GoodbaseColors::dark();
        let theme = Theme::global(cx);
        assert!(theme.is_dark());
        assert_eq!(theme.colors.background, dark.base_100);
        assert_eq!(theme.colors.foreground, dark.base_content);
        assert_eq!(theme.colors.primary, dark.primary);
        assert_eq!(theme.colors.border, dark.line);
        assert_eq!(theme.tokens.background.color, dark.base_100);
        assert_eq!(theme.tokens.primary.color, dark.primary);
        assert_eq!(theme.font_family.as_ref(), FONT_SANS);
        assert_eq!(theme.mono_font_family.as_ref(), FONT_MONO);
        assert_eq!(theme.font_size, CompactMetrics::BODY_TEXT);
        assert_eq!(theme.mono_font_size, CompactMetrics::MONO_METADATA);
        assert_eq!(theme.radius, CompactMetrics::BUTTON_RADIUS);
        assert_eq!(theme.radius_lg, CompactMetrics::PANEL_RADIUS);

        let base_theme = gpui_kit::base::Theme::global(cx);
        assert_eq!(base_theme.tokens.colors.primary, dark.primary);
        assert_eq!(base_theme.tokens.radius.md, CompactMetrics::BUTTON_RADIUS);
    });

    let (_root, cx) = cx.add_window_view(|window, cx| {
        let view = cx.new(|_| ThemeGalleryView);
        Root::new(view, window, cx)
    });

    cx.update(|window, cx| {
        window.draw(cx).clear(cx);
    });

    cx.update(|window, cx| {
        apply_theme(ThemePreference::Light, Some(window), cx);

        let light = GoodbaseColors::light();
        let theme = Theme::global(cx);
        assert!(!theme.is_dark());
        assert_eq!(theme.colors.background, light.base_100);
        assert_eq!(theme.colors.foreground, light.base_content);
        assert_eq!(theme.colors.primary, light.primary);
        assert_eq!(theme.colors.border, light.line);
        assert_eq!(theme.tokens.background.color, light.base_100);
        assert_eq!(theme.tokens.primary.color, light.primary);
        assert_eq!(theme.font_family.as_ref(), FONT_SANS);
        assert_eq!(theme.mono_font_family.as_ref(), FONT_MONO);

        let base_theme = gpui_kit::base::Theme::global(cx);
        assert_eq!(base_theme.tokens.colors.background, light.base_100);

        window.draw(cx).clear(cx);
    });
}
