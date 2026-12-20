//! Compact Goodbase `DESIGN.md` theme tokens and shared desktop widgets on `gpui-kit`.

use std::borrow::Cow;

use gpui_kit::component::theme::{Colorize as _, Theme, ThemeColor, ThemeMode};
use gpui_kit::{
    App, Div, FontWeight, Global, Hsla, ParentElement as _, Pixels, Rgba, Styled as _, Window, div,
    px,
};

/// Canonical UI sans-serif family declared in `DESIGN.md`.
pub const FONT_SANS: &str = "DM Sans";

/// Canonical monospace family declared in `DESIGN.md`.
pub const FONT_MONO: &str = "JetBrains Mono";

/// Bundled variable TrueType font for `DM Sans`, decompressed from Goodbase's
/// `goodbase-web/public/fonts/dm-sans-latin-wght-normal.woff2` so GPUI's native
/// text systems (`fontdb`, CoreText, DirectWrite) load it directly via `add_fonts`.
pub const DM_SANS_TTF: &[u8] = include_bytes!("../assets/fonts/dm-sans-latin-wght-normal.ttf");

/// Bundled variable TrueType font for `JetBrains Mono`, decompressed from Goodbase's
/// `goodbase-web/public/fonts/jetbrains-mono-latin-wght-normal.woff2`.
pub const JETBRAINS_MONO_TTF: &[u8] =
    include_bytes!("../assets/fonts/jetbrains-mono-latin-wght-normal.ttf");

struct BundledFontsLoaded;

impl Global for BundledFontsLoaded {}

/// Appearance mode stored in device-local app preferences.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, serde::Serialize, serde::Deserialize)]
pub enum ThemePreference {
    #[default]
    System,
    Light,
    Dark,
}

/// Registers Goodbase's bundled `DM Sans` and `JetBrains Mono` TrueType fonts
/// with GPUI's text system once per [`App`].
pub fn register_bundled_fonts(cx: &mut App) -> gpui_kit::Result<()> {
    if cx.has_global::<BundledFontsLoaded>() {
        return Ok(());
    }

    cx.text_system().add_fonts(vec![
        Cow::Borrowed(DM_SANS_TTF),
        Cow::Borrowed(JETBRAINS_MONO_TTF),
    ])?;
    cx.set_global(BundledFontsLoaded);
    Ok(())
}

/// Converts CSS Color 4 OKLCH coordinates into a GPUI [`Hsla`] color.
///
/// - `l`: perceptual lightness in `0.0..=1.0` (CSS `0%..=100%`)
/// - `c`: chroma (`>= 0.0`)
/// - `h`: hue angle in degrees (`0.0..360.0`)
///
/// Uses the Björn Ottosson OKLab -> LMS -> linear sRGB matrix, clamps linear
/// sRGB channels to the displayable `0.0..=1.0` gamut, applies the sRGB
/// transfer curve, and converts to GPUI [`Hsla`].
pub fn oklch(l: f32, c: f32, h: f32) -> Hsla {
    let l = f64::from(l);
    let c = f64::from(c);
    let h_rad = f64::from(h).to_radians();

    let a = c * h_rad.cos();
    let b = c * h_rad.sin();

    let l_ = l + 0.396_337_777_4 * a + 0.215_803_757_3 * b;
    let m_ = l - 0.105_561_345_8 * a - 0.063_854_172_8 * b;
    let s_ = l - 0.089_484_177_5 * a - 1.291_485_548_0 * b;

    let l_lin = l_ * l_ * l_;
    let m_lin = m_ * m_ * m_;
    let s_lin = s_ * s_ * s_;

    let r_lin = 4.076_741_662_1 * l_lin - 3.307_711_591_3 * m_lin + 0.230_969_929_2 * s_lin;
    let g_lin = -1.268_438_004_6 * l_lin + 2.609_757_401_1 * m_lin - 0.341_319_396_5 * s_lin;
    let b_lin = -0.004_196_086_3 * l_lin - 0.703_418_614_7 * m_lin + 1.707_614_701_0 * s_lin;

    let rgba = Rgba {
        r: linear_to_srgb(r_lin) as f32,
        g: linear_to_srgb(g_lin) as f32,
        b: linear_to_srgb(b_lin) as f32,
        a: 1.0,
    };

    Hsla::from(rgba)
}

fn linear_to_srgb(channel: f64) -> f64 {
    let clamped = channel.clamp(0.0, 1.0);
    if clamped <= 0.003_130_8 {
        12.92 * clamped
    } else {
        1.055 * clamped.powf(1.0 / 2.4) - 0.055
    }
}

/// Interpolates two OKLCH colors using CSS `color-mix(in oklch, first share, second)`
/// with shorter-arc hue interpolation.
fn mix_oklch(first: (f32, f32, f32), second: (f32, f32, f32), share: f32) -> Hsla {
    let (l1, c1, h1) = first;
    let (l2, c2, h2) = second;

    let mut delta = h2 - h1;
    if delta > 180.0 {
        delta -= 360.0;
    } else if delta < -180.0 {
        delta += 360.0;
    }

    let rest = 1.0 - share;
    let l = l1 * share + l2 * rest;
    let c = c1 * share + c2 * rest;
    let h = (h1 + delta * rest).rem_euclid(360.0);

    oklch(l, c, h)
}

/// Complete Goodbase `DESIGN.md` semantic palette derived directly from canonical
/// OKLCH coordinates (`packages/theme/tokens.css`).
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct GoodbaseColors {
    pub base_100: Hsla,
    pub base_200: Hsla,
    pub base_300: Hsla,
    pub base_content: Hsla,
    pub primary: Hsla,
    pub primary_content: Hsla,
    pub secondary: Hsla,
    pub secondary_content: Hsla,
    pub accent: Hsla,
    pub accent_content: Hsla,
    pub neutral: Hsla,
    pub neutral_content: Hsla,
    pub info: Hsla,
    pub info_content: Hsla,
    pub success: Hsla,
    pub success_content: Hsla,
    pub warning: Hsla,
    pub warning_content: Hsla,
    pub error: Hsla,
    pub error_content: Hsla,
    pub line: Hsla,
    pub line_soft: Hsla,
    pub text_muted: Hsla,
}

impl GoodbaseColors {
    /// Paper-like light palette matching `[data-theme="light"]` in `packages/theme/tokens.css`.
    pub fn light() -> Self {
        let base_100_oklch = (0.98, 0.005, 90.0);
        let base_content_oklch = (0.15, 0.02, 270.0);

        Self {
            base_100: oklch(base_100_oklch.0, base_100_oklch.1, base_100_oklch.2),
            base_200: oklch(0.95, 0.008, 90.0),
            base_300: oklch(0.88, 0.012, 90.0),
            base_content: oklch(
                base_content_oklch.0,
                base_content_oklch.1,
                base_content_oklch.2,
            ),
            primary: oklch(0.45, 0.2, 145.0),
            primary_content: oklch(0.98, 0.01, 145.0),
            secondary: oklch(0.50, 0.15, 45.0),
            secondary_content: oklch(0.98, 0.01, 45.0),
            accent: oklch(0.50, 0.18, 200.0),
            accent_content: oklch(0.98, 0.01, 200.0),
            neutral: oklch(0.25, 0.02, 270.0),
            neutral_content: oklch(0.95, 0.005, 270.0),
            info: oklch(0.50, 0.18, 240.0),
            info_content: oklch(0.98, 0.01, 240.0),
            success: oklch(0.50, 0.22, 145.0),
            success_content: oklch(0.98, 0.01, 145.0),
            warning: oklch(0.60, 0.2, 85.0),
            warning_content: oklch(0.15, 0.02, 85.0),
            error: oklch(0.50, 0.25, 25.0),
            error_content: oklch(0.98, 0.02, 25.0),
            line: mix_oklch(base_content_oklch, base_100_oklch, 0.12),
            line_soft: mix_oklch(base_content_oklch, base_100_oklch, 0.07),
            text_muted: mix_oklch(base_content_oklch, base_100_oklch, 0.65),
        }
    }

    /// Industrial-terminal dark palette matching `[data-theme="dark"]` in `packages/theme/tokens.css`.
    pub fn dark() -> Self {
        let base_100_oklch = (0.08, 0.01, 270.0);
        let base_content_oklch = (0.92, 0.01, 90.0);

        Self {
            base_100: oklch(base_100_oklch.0, base_100_oklch.1, base_100_oklch.2),
            base_200: oklch(0.06, 0.008, 270.0),
            base_300: oklch(0.12, 0.012, 270.0),
            base_content: oklch(
                base_content_oklch.0,
                base_content_oklch.1,
                base_content_oklch.2,
            ),
            primary: oklch(0.85, 0.18, 145.0),
            primary_content: oklch(0.10, 0.02, 145.0),
            secondary: oklch(0.70, 0.12, 45.0),
            secondary_content: oklch(0.10, 0.02, 45.0),
            accent: oklch(0.75, 0.15, 200.0),
            accent_content: oklch(0.10, 0.02, 200.0),
            neutral: oklch(0.20, 0.015, 270.0),
            neutral_content: oklch(0.80, 0.01, 270.0),
            info: oklch(0.70, 0.15, 240.0),
            info_content: oklch(0.95, 0.01, 240.0),
            success: oklch(0.80, 0.2, 145.0),
            success_content: oklch(0.10, 0.02, 145.0),
            warning: oklch(0.85, 0.18, 85.0),
            warning_content: oklch(0.15, 0.02, 85.0),
            error: oklch(0.70, 0.22, 25.0),
            error_content: oklch(0.95, 0.02, 25.0),
            line: mix_oklch(base_content_oklch, base_100_oklch, 0.12),
            line_soft: mix_oklch(base_content_oklch, base_100_oklch, 0.07),
            text_muted: mix_oklch(base_content_oklch, base_100_oklch, 0.65),
        }
    }

    /// Returns the palette matching a resolved `gpui-component` [`ThemeMode`].
    pub fn for_mode(mode: ThemeMode) -> Self {
        match mode {
            ThemeMode::Light => Self::light(),
            ThemeMode::Dark => Self::dark(),
        }
    }

    /// Returns the palette matching the active global [`Theme`] on `cx`.
    pub fn for_app(cx: &App) -> Self {
        if cx.has_global::<Theme>() && Theme::global(cx).is_dark() {
            Self::dark()
        } else {
            Self::light()
        }
    }
}

/// Single compact desktop density scale matching `DESIGN.md`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct CompactMetrics;

impl CompactMetrics {
    pub const SIDEBAR_WIDTH: Pixels = px(200.0);
    pub const TOP_BAR_HEIGHT: Pixels = px(40.0);
    pub const STATUS_BAR_HEIGHT: Pixels = px(26.0);
    pub const ROW_HEIGHT: Pixels = px(30.0);
    pub const BUTTON_RADIUS: Pixels = px(4.0);
    pub const PANEL_RADIUS: Pixels = px(6.0);
    pub const BADGE_RADIUS: Pixels = px(2.0);
    pub const INPUT_RADIUS: Pixels = px(0.0);
    pub const HAIRLINE_BORDER: Pixels = px(1.0);
    pub const BODY_TEXT: Pixels = px(14.0);
    pub const MONO_METADATA: Pixels = px(12.0);
    pub const UPPERCASE_LABEL: Pixels = px(11.0);
}

/// Resolves a stored [`ThemePreference`] against the current window or OS appearance.
pub fn resolve_theme_mode(
    preference: ThemePreference,
    window: Option<&Window>,
    cx: &App,
) -> ThemeMode {
    match preference {
        ThemePreference::Light => ThemeMode::Light,
        ThemePreference::Dark => ThemeMode::Dark,
        ThemePreference::System => {
            let appearance = if let Some(window) = window {
                window.appearance()
            } else {
                cx.window_appearance()
            };
            ThemeMode::from(appearance)
        }
    }
}

/// Applies Goodbase's exact OKLCH palette, compact radii, and bundled fonts onto
/// `gpui-component`'s global [`Theme`] and projects them to `gpui-base`.
pub fn apply_theme(preference: ThemePreference, window: Option<&mut Window>, cx: &mut App) {
    let mode = match preference {
        ThemePreference::Light => ThemeMode::Light,
        ThemePreference::Dark => ThemeMode::Dark,
        ThemePreference::System => {
            let appearance = if let Some(window) = window.as_ref() {
                window.appearance()
            } else {
                cx.window_appearance()
            };
            ThemeMode::from(appearance)
        }
    };

    let _ = register_bundled_fonts(cx);

    // Switch mode first so `Theme::change` initializes globals and loads the
    // base mode config; then apply Goodbase tokens in a second `Theme::update`
    // call so `Theme::edit` does not overwrite them with the default config.
    Theme::change(mode, window, cx);

    let colors = GoodbaseColors::for_mode(mode);
    let dark = mode.is_dark();

    Theme::update(cx, |theme| {
        theme.font_family = FONT_SANS.into();
        theme.mono_font_family = FONT_MONO.into();
        theme.font_size = CompactMetrics::BODY_TEXT;
        theme.mono_font_size = CompactMetrics::MONO_METADATA;
        theme.radius = CompactMetrics::BUTTON_RADIUS;
        theme.radius_lg = CompactMetrics::PANEL_RADIUS;
        theme.window_radius = px(0.0);
        theme.shadow = false;
        theme.focus_ring = true;
        apply_goodbase_colors(&mut theme.colors, &colors, dark);
    });
}

fn apply_goodbase_colors(tc: &mut ThemeColor, colors: &GoodbaseColors, dark: bool) {
    let active_darken = if dark { 0.15 } else { 0.10 };
    let soft_darken = if dark { 0.12 } else { 0.06 };
    let transparent = Hsla::transparent_black();

    tc.background = colors.base_100;
    tc.foreground = colors.base_content;
    tc.border = colors.line;
    tc.input = colors.line;
    tc.ring = colors.primary;
    tc.caret = colors.primary;
    tc.selection = colors.primary.opacity(0.30);
    tc.muted = colors.base_200;
    tc.muted_foreground = colors.text_muted;
    tc.accent = colors.base_200;
    tc.accent_foreground = colors.base_content;
    tc.accordion = colors.base_100;
    tc.group_box = colors.base_200;
    tc.group_box_foreground = colors.base_content;
    tc.popover = colors.base_200;
    tc.popover_foreground = colors.base_content;
    tc.overlay = if dark {
        colors.base_200.opacity(0.65)
    } else {
        colors.base_content.opacity(0.25)
    };
    tc.window_border = colors.line;

    tc.primary = colors.primary;
    tc.primary_foreground = colors.primary_content;
    tc.primary_hover = colors.base_100.blend(colors.primary.opacity(0.90));
    tc.primary_active = colors.primary.darken(active_darken);

    tc.secondary = colors.base_200;
    tc.secondary_foreground = colors.base_content;
    tc.secondary_hover = colors.base_300;
    tc.secondary_active = colors.base_300.darken(soft_darken);

    tc.danger = colors.error;
    tc.danger_foreground = colors.error_content;
    tc.danger_hover = colors.base_100.blend(colors.error.opacity(0.90));
    tc.danger_active = colors.error.darken(active_darken);

    tc.info = colors.info;
    tc.info_foreground = colors.info_content;
    tc.info_hover = colors.base_100.blend(colors.info.opacity(0.90));
    tc.info_active = colors.info.darken(active_darken);

    tc.success = colors.success;
    tc.success_foreground = colors.success_content;
    tc.success_hover = colors.base_100.blend(colors.success.opacity(0.90));
    tc.success_active = colors.success.darken(active_darken);

    tc.warning = colors.warning;
    tc.warning_foreground = colors.warning_content;
    tc.warning_hover = colors.base_100.blend(colors.warning.opacity(0.90));
    tc.warning_active = colors.warning.darken(active_darken);

    tc.button = colors.base_200;
    tc.button_foreground = colors.base_content;
    tc.button_hover = colors.base_300;
    tc.button_active = colors.base_300.darken(soft_darken);

    tc.button_primary = tc.primary;
    tc.button_primary_foreground = tc.primary_foreground;
    tc.button_primary_hover = tc.primary_hover;
    tc.button_primary_active = tc.primary_active;

    tc.button_secondary = tc.secondary;
    tc.button_secondary_foreground = tc.secondary_foreground;
    tc.button_secondary_hover = tc.secondary_hover;
    tc.button_secondary_active = tc.secondary_active;

    tc.button_danger = colors.base_100.blend(colors.error.opacity(0.12));
    tc.button_danger_foreground = colors.error;
    tc.button_danger_hover = colors.base_100.blend(colors.error.opacity(0.20));
    tc.button_danger_active = colors.base_100.blend(colors.error.opacity(0.28));

    tc.button_info = colors.base_100.blend(colors.info.opacity(0.12));
    tc.button_info_foreground = colors.info;
    tc.button_info_hover = colors.base_100.blend(colors.info.opacity(0.20));
    tc.button_info_active = colors.base_100.blend(colors.info.opacity(0.28));

    tc.button_success = colors.base_100.blend(colors.success.opacity(0.12));
    tc.button_success_foreground = colors.success;
    tc.button_success_hover = colors.base_100.blend(colors.success.opacity(0.20));
    tc.button_success_active = colors.base_100.blend(colors.success.opacity(0.28));

    tc.button_warning = colors.base_100.blend(colors.warning.opacity(0.12));
    tc.button_warning_foreground = colors.warning;
    tc.button_warning_hover = colors.base_100.blend(colors.warning.opacity(0.20));
    tc.button_warning_active = colors.base_100.blend(colors.warning.opacity(0.28));

    tc.sidebar = colors.base_200;
    tc.sidebar_foreground = colors.base_content;
    tc.sidebar_border = colors.line;
    tc.sidebar_accent = colors.base_200.blend(colors.primary.opacity(0.12));
    tc.sidebar_accent_foreground = colors.primary;
    tc.sidebar_primary = colors.primary;
    tc.sidebar_primary_foreground = colors.primary_content;

    tc.title_bar = colors.base_200;
    tc.title_bar_border = colors.line;
    tc.status_bar = colors.base_200;
    tc.status_bar_border = colors.line;

    tc.tab_bar = colors.base_200;
    tc.tab_bar_segmented = colors.base_300;
    tc.tab = transparent;
    tc.tab_foreground = colors.text_muted;
    tc.tab_active = colors.base_100;
    tc.tab_active_foreground = colors.base_content;

    tc.list = colors.base_100;
    tc.list_even = colors.base_100;
    tc.list_head = colors.base_200;
    tc.list_hover = colors.base_200;
    tc.list_active = colors.primary.opacity(0.12);
    tc.list_active_border = colors.primary.opacity(0.60);
    tc.list_highlight_foreground = colors.primary;

    tc.table = colors.base_100;
    tc.table_even = colors.base_100;
    tc.table_head = colors.base_200;
    tc.table_head_foreground = colors.text_muted;
    tc.table_foot = colors.base_200;
    tc.table_foot_foreground = colors.text_muted;
    tc.table_hover = colors.base_200;
    tc.table_active = colors.primary.opacity(0.12);
    tc.table_active_border = colors.primary.opacity(0.60);
    tc.table_row_border = colors.line_soft;

    tc.description_list_label = colors.base_200;
    tc.description_list_label_foreground = colors.text_muted;
    tc.drag_border = colors.primary.opacity(0.65);
    tc.drop_target = colors.primary.opacity(0.15);

    tc.link = colors.primary;
    tc.link_hover = colors.primary;
    tc.link_active = colors.primary;
    tc.progress_bar = colors.primary;

    tc.scrollbar = transparent;
    tc.scrollbar_thumb = colors.base_100.blend(colors.base_content.opacity(0.22));
    tc.scrollbar_thumb_hover = colors.base_100.blend(colors.base_content.opacity(0.38));

    tc.skeleton = colors.base_300;
    tc.slider_bar = colors.primary;
    tc.slider_thumb = colors.primary_content;
    tc.switch = colors.base_300;
    tc.switch_thumb = colors.base_100;

    tc.red = colors.error;
    tc.red_light = colors.base_100.blend(colors.error.opacity(0.75));
    tc.green = colors.success;
    tc.green_light = colors.base_100.blend(colors.success.opacity(0.75));
    tc.blue = colors.info;
    tc.blue_light = colors.base_100.blend(colors.info.opacity(0.75));
    tc.yellow = colors.warning;
    tc.yellow_light = colors.base_100.blend(colors.warning.opacity(0.75));
    tc.cyan = colors.accent;
    tc.cyan_light = colors.base_100.blend(colors.accent.opacity(0.75));
    tc.magenta = colors.secondary;
    tc.magenta_light = colors.base_100.blend(colors.secondary.opacity(0.75));

    tc.chart_1 = colors.primary;
    tc.chart_2 = colors.info;
    tc.chart_3 = colors.accent;
    tc.chart_4 = colors.warning;
    tc.chart_5 = colors.secondary;
    tc.chart_bullish = colors.success;
    tc.chart_bearish = colors.error;
    tc.chart_grid = colors.line_soft;
}

/// Connection or runtime health state rendered by [`status_lamp`].
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum StatusLampState {
    Connected,
    Warning,
    #[default]
    Idle,
}

/// Compact `GB` square brand mark paired with a monospace product wordmark.
pub fn brand_mark(mark: &str, name: &str, colors: &GoodbaseColors) -> Div {
    div()
        .flex()
        .flex_row()
        .items_center()
        .gap(px(8.0))
        .child(
            div()
                .flex()
                .flex_shrink_0()
                .items_center()
                .justify_center()
                .w(px(24.0))
                .h(px(24.0))
                .rounded(CompactMetrics::BADGE_RADIUS)
                .border(CompactMetrics::HAIRLINE_BORDER)
                .border_color(colors.primary.opacity(0.25))
                .bg(colors.primary.opacity(0.15))
                .font_family(FONT_MONO)
                .text_size(CompactMetrics::MONO_METADATA)
                .font_weight(FontWeight::BOLD)
                .text_color(colors.primary)
                .child(mark.to_string()),
        )
        .child(
            div()
                .font_family(FONT_MONO)
                .text_size(CompactMetrics::BODY_TEXT)
                .font_weight(FontWeight::SEMIBOLD)
                .text_color(colors.base_content)
                .truncate()
                .child(name.to_string()),
        )
}

/// Compact account tile used in the account chooser and sidebar footer.
pub fn account_tile(initials: &str, name: &str, role: &str, colors: &GoodbaseColors) -> Div {
    div()
        .flex()
        .flex_row()
        .items_center()
        .gap(px(8.0))
        .min_h(CompactMetrics::ROW_HEIGHT)
        .px(px(8.0))
        .py(px(6.0))
        .rounded(CompactMetrics::BUTTON_RADIUS)
        .bg(colors.base_200)
        .border(CompactMetrics::HAIRLINE_BORDER)
        .border_color(colors.line)
        .child(
            div()
                .flex()
                .flex_shrink_0()
                .items_center()
                .justify_center()
                .w(px(24.0))
                .h(px(24.0))
                .rounded(CompactMetrics::BADGE_RADIUS)
                .border(CompactMetrics::HAIRLINE_BORDER)
                .border_color(colors.line)
                .bg(colors.base_100)
                .font_family(FONT_MONO)
                .text_size(CompactMetrics::UPPERCASE_LABEL)
                .font_weight(FontWeight::SEMIBOLD)
                .text_color(colors.base_content)
                .child(initials.to_string()),
        )
        .child(
            div()
                .flex()
                .flex_col()
                .flex_1()
                .min_w(px(0.0))
                .gap(px(1.0))
                .child(
                    div()
                        .font_family(FONT_SANS)
                        .text_size(CompactMetrics::BODY_TEXT)
                        .font_weight(FontWeight::MEDIUM)
                        .text_color(colors.base_content)
                        .truncate()
                        .child(name.to_string()),
                )
                .child(
                    div()
                        .font_family(FONT_MONO)
                        .text_size(CompactMetrics::UPPERCASE_LABEL)
                        .font_weight(FontWeight::SEMIBOLD)
                        .text_color(colors.text_muted)
                        .truncate()
                        .child(role.to_uppercase()),
                ),
        )
}

/// Compact status bar indicator pairing a semantic lamp dot with a monospace label.
pub fn status_lamp(state: StatusLampState, label: &str, colors: &GoodbaseColors) -> Div {
    let (dot_color, label_color) = match state {
        StatusLampState::Connected => (colors.success, colors.base_content),
        StatusLampState::Warning => (colors.warning, colors.warning),
        StatusLampState::Idle => (colors.text_muted, colors.text_muted),
    };

    div()
        .flex()
        .flex_row()
        .items_center()
        .gap(px(6.0))
        .h(CompactMetrics::STATUS_BAR_HEIGHT)
        .px(px(6.0))
        .child(
            div()
                .flex_shrink_0()
                .w(px(7.0))
                .h(px(7.0))
                .rounded_full()
                .bg(dot_color),
        )
        .child(
            div()
                .font_family(FONT_MONO)
                .text_size(CompactMetrics::MONO_METADATA)
                .font_weight(FontWeight::MEDIUM)
                .text_color(label_color)
                .whitespace_nowrap()
                .child(label.to_string()),
        )
}

/// Industrial-terminal empty state panel matching `DESIGN.md`.
pub fn empty_state(title: &str, description: &str, colors: &GoodbaseColors) -> Div {
    div()
        .flex()
        .flex_col()
        .items_start()
        .gap(px(6.0))
        .w_full()
        .p(px(16.0))
        .rounded(CompactMetrics::PANEL_RADIUS)
        .bg(colors.base_200)
        .border(CompactMetrics::HAIRLINE_BORDER)
        .border_color(colors.line)
        .child(
            div()
                .font_family(FONT_MONO)
                .text_size(CompactMetrics::UPPERCASE_LABEL)
                .font_weight(FontWeight::SEMIBOLD)
                .text_color(colors.base_content)
                .child(title.to_uppercase()),
        )
        .child(
            div()
                .font_family(FONT_SANS)
                .text_size(CompactMetrics::BODY_TEXT)
                .text_color(colors.text_muted)
                .child(description.to_string()),
        )
}

/// Industrial-terminal error panel matching `DESIGN.md`.
pub fn error_panel(title: &str, detail: &str, colors: &GoodbaseColors) -> Div {
    div()
        .flex()
        .flex_col()
        .items_start()
        .gap(px(6.0))
        .w_full()
        .p(px(16.0))
        .rounded(CompactMetrics::PANEL_RADIUS)
        .bg(colors.base_100.blend(colors.error.opacity(0.08)))
        .border(CompactMetrics::HAIRLINE_BORDER)
        .border_color(colors.error.opacity(0.45))
        .child(
            div()
                .flex()
                .flex_row()
                .items_center()
                .gap(px(6.0))
                .child(
                    div()
                        .flex_shrink_0()
                        .w(px(6.0))
                        .h(px(6.0))
                        .rounded(CompactMetrics::BADGE_RADIUS)
                        .bg(colors.error),
                )
                .child(
                    div()
                        .font_family(FONT_MONO)
                        .text_size(CompactMetrics::UPPERCASE_LABEL)
                        .font_weight(FontWeight::SEMIBOLD)
                        .text_color(colors.error)
                        .child(title.to_uppercase()),
                ),
        )
        .child(
            div()
                .font_family(FONT_SANS)
                .text_size(CompactMetrics::BODY_TEXT)
                .text_color(colors.base_content)
                .child(detail.to_string()),
        )
}
