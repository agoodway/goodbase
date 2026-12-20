# GoodBase visual design system

Read this file before designing or changing UI, in the upstream apps or in a
user app. It is the shared visual reference for human contributors and AI
agents. Preserve the established identity when adding features or improving
usability.

GoodBase shares its identity with GoodFlows and GoodIssues. The tokens,
typefaces and component vocabulary here are the same in all three, so the
products read as one family. When the guides disagree about a shared rule,
fix the disagreement instead of letting the apps drift apart.

## Identity and priorities

GoodBase is the base for working tools: dashboards, account administration,
API keys and the admin screens an operator uses. Its UI uses an **industrial
terminal** aesthetic: compact information, precise alignment, monospace
metadata, restrained surfaces, and green actions. The influences are
command-line interfaces, Bloomberg Terminal, Dieter Rams, and modern IDEs.

- Make status, hierarchy, and the next action easy to scan.
- Prefer consistent shared components over a distinctive treatment per feature.
- Use borders, spacing, and typography to separate information. Avoid
  decorative cards, oversized headings, heavy shadows, and large rounded
  containers.
- Keep the terminal vocabulary intentional: uppercase section labels, compact
  badges, slash-separated breadcrumbs, `// ` navigation group labels, `$ `
  command prompts, and technical metadata are established conventions. Body
  copy and action labels stay readable, plain language.
- Improve contrast, field boundaries, focus, and error feedback within this
  system. A usability fix should not introduce a new visual identity.

## Native iOS screens

Use SwiftUI's `NavigationStack`, `List`, `Form` and system text styles. Keep
the product mark and green tint, with semantic backgrounds and separate light
and dark tints. Reserve monospace for identifiers and status. The CSS and
markup rules below apply to web screens.

Keep the account menu visible on account screens. Route incoming links through
the switch confirmation. Label live and offline states in text, keep saved
rows readable and disable writes offline. Distinguish a list with no saved
copy from a successful empty result. Check long account names, large Dynamic
Type, VoiceOver labels and 44-point touch targets on a compact iPhone. Verify
the same navigation in landscape and on iPad.

## The rule

The interface stays consistent because pages do not invent their own
controls. Before writing markup, look in the shared components below. If one
covers the control or layout, use it. Hand-written daisyUI or Tailwind for a
control the library already has is a bug. A page may pass `class` to a
component only to adjust layout (width, margin), never to restyle a variant
the component already defines.

### Where a component goes

Shared modules are drawn around UI patterns, not features, so every feature
gets the same behaviour from the same code. Place a component at the first
of these that fits:

1. **The page.** A component only one page uses stays in that page as a
   private function component.
2. **A pattern module.** The default for anything used in more than one
   place. A pattern module holds one kind of UI behaviour with its variants,
   takes generic attributes and slots (labels, values, `checked`, `kind`),
   and knows nothing about the product: a page maps its records to it. When
   no pattern fits, add a new pattern module named for the behaviour
   (`Choices`, never `RolePickers`).
3. **A feature module**, only for UI that is truly specific to a feature.
   All three must hold:
   - it shows the feature's own concept, one with no generic counterpart
     (the account switcher, a workflow run row, a line diff);
   - no other feature could use it with different data; if one could, it is
     a pattern and belongs in step 2;
   - it is built only from pattern components and theme tokens, adding no
     buttons, badges, colours or spacing of its own.

When a feature needs a common control to look or behave differently, add a
variant to the pattern (a `kind`, a `size`, a slot) and use it wherever it
applies. A feature-local copy of a pattern is a bug.

## Where things live

| Source | Responsibility |
| --- | --- |
| [app.css](app/apps/goodbase_web/assets/css/app.css) | Theme tokens, fonts, and the component classes, grouped under one heading per pattern module |
| [`GoodBaseWeb.Components.*`](app/apps/goodbase_web/lib/goodbase_web/components/) | The pattern modules: `Actions`, `Charts`, `Conversation`, `Forms`, `Dialogs`, `Data`, `Status`, `Page`, `Views`. All imported in `html_helpers/0` in `goodbase_web.ex`, so templates call `<.button>`, `<.table>` and so on directly |
| [CoreComponents](app/apps/goodbase_web/lib/goodbase_web/components/core_components.ex) | The base pieces the pattern modules build on: `icon/1`, the `show/2` and `hide/2` transitions, error translation |
| [Layouts](app/apps/goodbase_web/lib/goodbase_web/components/layouts.ex) | Public layout, dashboard shell, admin layout, sidebar, theme toggle, flash group. Aliased in `html_helpers/0`. `<.flash_group>` is rendered only here |
| [root.html.heex](app/apps/goodbase_web/lib/goodbase_web/components/layouts/root.html.heex) | Theme script, skip link, and the site-wide top bar that `:without_root_menu` hides |
| Feature modules | UI truly specific to one feature, such as [AccountSwitcher](app/apps/goodbase_web/lib/goodbase_web/components/account_switcher.ex). Not imported globally |

A pattern module starts with `use Phoenix.Component` and
`import GoodBaseWeb.CoreComponents`, plus any other pattern module it builds
on. Its `@moduledoc` names the pattern. Keep each pattern's classes under its
heading in `app.css`, in `@layer components`.

### In a user app

A user app builds its pages from the upstream patterns and does not edit the
upstream apps.

- Import `GoodBaseWeb.CoreComponents` and the `GoodBaseWeb.Components.*`
  pattern modules, and alias `GoodBaseWeb.Layouts`, in the user app's own
  `html_helpers`. Render pages in `Layouts.app`, the `dashboard` layout or
  `Layouts.admin` as the upstream pages do.
- The upstream stylesheet scans every umbrella app's `lib/`, so a user app's
  Tailwind utilities and these component classes need no asset setup.
- Place new components by the same order. A pattern the upstream lacks goes
  in the user app's own pattern module (`MyAppWeb.Components.<Pattern>`);
  only UI truly specific to a feature goes in a feature module.

Explicit user direction takes precedence over this guide; general design
skills must adapt to the established app identity.

The components are written by hand on the theme tokens. daisyUI supplies
only those tokens; no daisyUI component class appears in a template. Every
shared component renders on the superadmin page `/admin/components`; check a
design-system change there in both themes and at 400px.

## Color system

Use semantic Tailwind tokens (`bg-base-100`, `text-base-content`,
`text-primary`, `border-base-300`) or their CSS variables. Keep the values in
OKLCH; do not invent hex substitutes.

| Token | Dark | Light | Role |
| --- | --- | --- | --- |
| `base-100` | `oklch(8% 0.01 270)` | `oklch(98% 0.005 90)` | Main surface |
| `base-200` | `oklch(6% 0.008 270)` | `oklch(95% 0.008 90)` | Secondary surface: sidebar, menus, code |
| `base-300` | `oklch(12% 0.012 270)` | `oklch(88% 0.012 90)` | Borders and separators |
| `base-content` | `oklch(92% 0.01 90)` | `oklch(15% 0.02 270)` | Main text |
| `primary` | `oklch(85% 0.18 145)` | `oklch(45% 0.2 145)` | Green primary actions and selection |
| `primary-content` | `oklch(10% 0.02 145)` | `oklch(98% 0.01 145)` | Text on primary actions |
| `info` | `oklch(70% 0.15 240)` | `oklch(50% 0.18 240)` | Informational state |
| `success` | `oklch(80% 0.2 145)` | `oklch(50% 0.22 145)` | Healthy or successful state |
| `warning` | `oklch(85% 0.18 85)` | `oklch(60% 0.2 85)` | Warning or pending state |
| `error` | `oklch(70% 0.22 25)` | `oklch(50% 0.25 25)` | Failure or destructive action |

Three derived variables keep both themes in step. Use them instead of
hard-coding a lightness per theme:

| Variable | Definition | Role |
| --- | --- | --- |
| `--line` | 12% `base-content` over `base-100` | Panel, table and menu borders |
| `--line-soft` | 7% `base-content` over `base-100` | Row dividers inside a panel |
| `--text-muted` | 65% `base-content` over `base-100` | Secondary text (`.text-muted`) |

Dark is the aesthetic reference; light is the complementary paper-like theme.
The configured default is light, with dark preference support. The root layout
resolves the system preference to an explicit `data-theme` of `light` or
`dark`, and keeps the person's choice in `data-theme-preference` (`system`,
`light` or `dark`). Theme switching must not leave a panel in the other theme:
the sidebar follows the theme like every other surface.

There is one accent. `primary` marks the main action, the current item,
links, selection, and focus. `info`, `warning` and `error` appear only in
notices, flashes, field errors, the error badge, `Status.meter/1` warning
and error thresholds, and the impersonation chip
(`Layouts.impersonation_chip/1`), which uses `warning` so the top bar always
shows when someone is acting as another user.

Templates contain no hex values and no Tailwind palette colors (`red-600`,
`black`). Use paired content tokens on colored backgrounds. Text meets 4.5:1
and focus rings meet 3:1 in both themes; the contrast test checks the
pairings the components use. A status shown in color is also written in words
or an accessible name.

## Typography

Both families are self-hosted variable fonts in
`app/apps/goodbase_web/priv/static/fonts`, declared with `@font-face` in
`app.css`. Keep them self-hosted so a strict content security policy
(`font-src 'self'`) still renders them.

| Role | Treatment |
| --- | --- |
| Body and page titles | DM Sans (`font-sans`), system sans-serif fallback |
| Code, IDs, timestamps, metadata, breadcrumbs | JetBrains Mono (`font-mono`) |
| Shared buttons | JetBrains Mono, weight 500; 13px small / 14px medium |
| Standard page title | 16px on mobile / 18px from `sm`, semibold |
| Page subtitle | 14px, muted; wrap a slug or ID in `<code>` |
| Section card heading | Monospace, 11px, weight 600, uppercase, `0.05em` tracking |
| Table column heading | Monospace, 11px, weight 600, uppercase, `0.08em` tracking |
| Detail labels and values | 12px; muted labels, stronger values |
| Status badges | Monospace, 11px, weight 600, uppercase |

Keep small metadata secondary; do not use tiny captions for essential
guidance. Do not introduce another font family. Use sentence case for prose
and actions ("Create key", "API keys"); let heading and badge styles apply
uppercase. Show timestamps in monospace as `YYYY-MM-DD HH:MM UTC`.

Write every label in sentence case in the template, including badge text,
table headers and panel titles. Button text is never all caps. The uppercase
seen on panel titles, table headers, badges and dialog titles is applied by
CSS (`text-transform`), so the accessible text stays sentence case.

## Layout, surfaces, and spacing

- The dashboard shell is a sidebar, a top bar with breadcrumbs, the
  impersonation chip while impersonating, the theme toggle and the signed-in
  user's menu, then content on the subtle grid
  background (`.bg-grid`). Below 1024px the sidebar becomes a drawer.
- The sidebar holds the brand mark, navigation grouped under `// ` labels,
  and the account switcher at its foot.
- Main content uses 16px padding, increasing to 24px at `lg`, in a column of
  at most `max-w-5xl`. Public pages (home, log in, settings, OAuth consent)
  use `Layouts.app` with a `max-w-2xl` column (`wide` gives `max-w-5xl`),
  under the site-wide top bar.
- Admin pages use `Layouts.admin`: a top nav of the configured items, then
  the page title and content in a `max-w-7xl` column.
- Page headers have no bottom border; the panel that follows owns its border.
- Use the spacing rhythm 4, 8, 12, 16, 24, and 32px. Match the surrounding
  component instead of introducing arbitrary gaps.
- Panels and tables have a 1px `--line` border and a 6px radius; panels add a
  lightly tinted header and 16px body padding. Shared
  buttons and modals have a 4px radius. Tags, badges, navigation items, menus
  and code samples use 2px. Form fields use square corners. These differences
  are deliberate.
- Detail rows align labels left and values right with a soft divider. Long
  values wrap without displacing adjacent actions.
- Shadows appear only on things that float: menus, flash messages, modals.
- Stack columns on small screens. Tables become label/value rows below `md`.
  Wide code scrolls inside its own box, never the page.

## Shared components

Each lives in the module its pattern names: `GoodBaseWeb.Components.<Module>`,
or `GoodBaseWeb.CoreComponents` for `Core`.

| Component | Module | Use it for | Replaces |
| --- | --- | --- | --- |
| `icon/1` | Core | Every icon, as `<.icon name="hero-x-mark" />` | Heroicons modules, inline SVG |
| `button/1` | Actions | Every button and button-like link. Variants `primary`, `soft`, `ghost`, `outline`, `danger`; `size="sm"`; optional `icon` | `btn btn-primary` and other `btn` classes |
| `text_link/1` | Actions | A link inside running text | `text-primary hover:underline` on a `<.link>` |
| `input/1` | Forms | Every form field | `input`, `select`, `textarea` classes and hand-written error lines |
| `choice_group/1`, `check_option/1` | Forms | A list of checkbox choices with labels and descriptions, such as roles, permissions or API key scopes; `keep_disabled` still submits a ticked choice the user cannot change, `allow_empty` submits a blank when none is ticked | `checkbox` classes, hand-built option rows |
| `choice_group/1` with `type="radio"` | Forms | Picking exactly one of a few choices that each need a label or description, such as a plan or a delivery mode; `selected` takes the one picked value | `radio` classes, hand-written `type="radio"` inputs |
| `switch/1` | Forms | An on/off setting: alone it acts at once, such as a flag in a table row; with `field` it submits with a form, with a visible label and optional `:description` | `toggle` classes |
| `combobox/1` | Forms | A choice among many options, filtered as the person types; `multiple` shows chips, `clearable` adds a clear button | Long `select`s, hand-built autocomplete |
| `upload/1` | Forms | Every LiveView file upload: a drop zone stating what it accepts, optional already-stored `files` with `on_remove`, optional `preview` thumbnails, `disabled` state, and each file's progress, cancel button and errors (including Waffle errors) | A bare `live_file_input`, `file-input` and `progress` classes |
| `header/1` | Page | Page title, optional icon, subtitle, actions | A hand-written `<h1>` row |
| `panel/1` | Page | Every card section, with an optional title and icon | `card`, bordered `div` sections |
| `table/1` | Data | Every data table, including its empty state; a column's `sort` makes its header a sort link | `table table-zebra`, hand-written `<table>` |
| `view_nav/1`, `view_bar/1` | Views | A list page's saved views: the switcher (`layout` `menu` or `list`), the current view, Modified, Save, Save as new view and Reset | A hand-built views dropdown or toolbar |
| `save_view_dialog/1`, `delete_view_dialog/1`, `manage_views/1`, `column_picker/1` | Views | Naming, deleting, reordering and renaming saved views, and choosing a list's columns | Hand-built view forms and column checklists |
| `list/1` | Data | Label/value rows | Hand-written `<dl>` or flex rows |
| `status_badge/1` | Status | Every status. Kinds `neutral`, `primary`, `error`; optional `dot` | `badge badge-*` |
| `tag/1` | Status | A short literal value that keeps its casing: a key prefix, a step number | `<code class="...">` chips |
| `notice/1` | Status | A message that stays on the page. Kinds `neutral`, `info`, `warning`, `error`; optional `:title` and `:actions` | `alert alert-*` |
| `progress/1` | Status | Work with a known size, with a label and a readout; no `value` sweeps while the size is unknown; `kind="error"` for work that stopped | Hand-drawn bars |
| `skeleton/1` | Status | Placeholders in the `:loading` slot of `async_result`, shaped `line`, `block` or `avatar`, with a slow pulse | Spinners or blank space while content loads |
| `flash/1`, `Layouts.flash_group/1` | Status | Transient messages | `toast`, `alert` |
| `spinner/1` | Status | Work under way, beside words that say what; alone, pass `label` and it is announced as a status | `loading` classes, a hand-spun `hero-arrow-path` icon |
| `meter/1` | Status | Compact radial capacity or budget gauge (context window, quota, usage) with `warn_at`/`error_at` thresholds and an optional inner-block popover breakdown | Hand-drawn SVG rings or inline token gauges |
| `editor_dialog/1`, `dialog_actions/1` | Dialogs | Every modal form or message | `modal modal-open`, `modal-box`, `modal-action` |
| `confirm_dialog/1` | Dialogs | Every one-action confirmation | `data-confirm`, a hand-built confirm modal |
| `menu/1`, `menu_label/1`, `menu_separator/1` | Actions | A menu of links and actions opened from a trigger, with arrow-key movement and typeahead | Hand-written `dropdown` markup |
| `button_group/1`, `button_group_text/1` | Actions | Related buttons joined into one control, such as a pager or view modes; `orientation="vertical"` | Adjacent buttons with hand-tuned corners |
| `popover/1` | Actions | A quick form or explanation beside a control, opened from its trigger | Hand-built floating panels, `dropdown` markup holding forms |
| `split_button/1` | Actions | A one-click main action with related actions in a "…" menu, such as Approve and Approve with note | Two adjacent buttons, a hand-built menu beside a button |
| `sheet/1` | Dialogs | A panel docked to an edge (`right`, `left`, `top`, `bottom`) to edit or inspect beside the page; `bottom` is the phone drawer | Hand-built side panels and drawers |
| `accordion/1` | Data | Sections that open to show more, as native `<details>`; `exclusive` keeps one open | Hand-written `<details>` |
| `bubble/1`, `bubble_group/1` | Conversation | Framed conversational text. Variants `primary` (own), `neutral`, `outline`, `ghost`, `error`; `streaming` caret, `prose` formatting, optional `:reactions` | Chat bubbles in a page |
| `message/1`, `message_group/1` | Conversation | One message row: an `avatar/1`, `:header`, the bubble, `:footer`; `align="end"` for one's own | Hand-built chat rows |
| `composer/1` | Conversation | Inset auto-growing chat composer: one bordered field holding optional 72 × 48 attachment thumbnails, a borderless textarea (Enter sends, Shift+Enter adds a line), attach trigger, hint, square primary Send button, and `streaming` Stop button (`on_stop`) | Hand-built chat input rows and upload drawers |
| `reasoning_block/1` | Conversation | Collapsible reasoning/thinking disclosure above a bubble, with `state="thinking"` spinner and optional `duration` | Hand-written `<details>` around thinking text |
| `message_actions/1` | Conversation | Compact action strip under a bubble: optional `copy_value` (`copy_button/1`), `:action` icon buttons (`pressed` toggle state), and optional `:more` slot | Hand-built copy/feedback button rows |
| `citation/1`, `citation_list/1` | Conversation | Inline `[n]` citation badge (optional popover preview or link) and compact `:source` footer rail | Hand-styled superscript links and source lists |
| `approval_card/1` | Conversation | Inline turn-level confirmation: tool approval (`on_approve`/`on_deny`, optional `approve_variant="danger"`) or 1–3 structured questions via `choice_group/1`, plus compact resolved state | Hand-built inline approval boxes or misused modals |
| `secret_card/1` | Conversation | Inline masked credential/secret entry inside a conversation, with `on_submit`/`on_cancel` and safe resolved state (never echoes the secret) | Hand-built inline password boxes |
| `copy_button/1` | Actions | Copying an id, token or command to the clipboard | A hand-written clipboard hook |
| `code_block/1` | Data | Shell commands, config files and JSON; optional header bar with `title`, `language`, and `copy` (`copy_button/1`, requires `id`) | `<pre>` blocks |
| `empty_state/1` | Data | Empty results, with the action that fills them | Centered placeholder text |
| `avatar/1` | Data | A person or account beside their name: an image, or the name's first letter. `size="sm"` in the top bar | `avatar` classes, a hand-built initial square |
| `steps/1` | Data | Numbered steps in order, with `done`, `current`, `running` (spinner), and `error` states; optional `compact` sizing and `collapsible` `<details>` frame | `steps` classes, `<.tag>` numbers in a hand-built list |
| `run_list/1` | Data | Scannable list of tool calls, tasks, or agent operations (`pending`, `running`, `done`, `error`), with trailing duration and optional row expansion | Hand-built tool-call cards and execution lists |
| `stats/1` | Data | Key numbers as tiles in one bordered grid, each with a label and an optional muted description | `stats`/`stat` classes, hand-built number cards |
| `bar_chart/1` | Charts | A count over time, oldest first, as vertical bars on a zero baseline, with its values in a table for screen readers | Hand-drawn SVG or a chart library |
| `bar_list/1` | Charts | A ranked list of counts, largest first, each label over a bar of its share of the top row: top pages, sources, events | A table with a hand-built bar column |
| `timeline/1` | Data | Events in order, such as a record's history, each with its time as `YYYY-MM-DD HH:MM UTC` | `timeline` classes, a hand-built event list |
| `load_more/1` | Data | The "Load more" button under a cursor-paged list, rendered while there is more | A hand-written centered `outline` button |
| `tabs/1` | Page | Switching between views of one thing on the same page, such as HTML and text previews | `tabs`/`tab` classes, hand-built tab rows |
| `form_actions/1` | Forms | The button row at the end of a form | A hand-written flex row |
| `breadcrumbs/1` | Page | The top bar trail, fed by the LiveView's `breadcrumbs` assign | A hand-written trail |

Button variants:

- `primary`: the one main action of a page or dialog.
- `soft`: the default, for secondary actions.
- `ghost`: quiet row and header actions, and Cancel.
- `outline`: quiet bordered actions such as pagers and retries.
- `danger`: the confirm button of a destructive dialog. A row's "Revoke" or
  "Delete" is `ghost`; it opens the dialog that holds the `danger` button.

Preserve link versus button semantics, LiveView events, disabled states, and
permission checks.

`input/1` keeps the label visible, draws a clear boundary, and puts each
error under its field with an icon and words. Each error line has an id that
the field names in `aria-describedby`. Prefer the defaults; a custom `class`
replaces the default classes and requires complete styling. Do not use a
placeholder as the only label.

`table/1` has row rules and no zebra striping. Rows react to the pointer only
when they can be clicked. Below `md` each row stacks into label/value pairs.
Pass `empty` with an `:empty_state` slot; the empty state renders outside the
stream container, so for a stream that a filter can empty and refill, render
`empty_state/1` beside the table instead. To replace a row's trailing columns
with one note, pass `span_from` (a function of the row that
returns a column index, or nil for a normal row) with a `:span` slot; the slot
renders in one cell spanning the columns from that index on, and below `md` it
shows without a label. To show more about a row on demand, pass `row_open`
(a function of the row that returns whether it is open) with a `:details`
slot; an open row gets a full-width row directly below it, id
`<row id>-details`, on a lightly tinted surface, and below `md` it shows
without a label. `row_open` is for list rows only: a stream tracks one DOM
id per item, so a details row would be orphaned on delete or reset, and
`table/1` raises if `rows` is a stream. The page owns the open state and
puts the toggle, a `ghost` icon button with `aria-expanded`, `aria-controls`
naming the details row while it is open (and no `aria-controls` while it is
closed, since the row does not exist then) and an accessible name naming the
row, in the row's first column. Do not hand-write `colspan` cells in a page.

A dialog is rendered conditionally by its LiveView and names what closes it:
an event, or a `JS` command such as `JS.patch(path)` for a dialog its URL
opens (`/new`, `/:id/edit`). Escape, the ESC button and a click outside the
panel all run it. A destructive row action opens a `confirm_dialog/1` whose
`on_confirm` is a `JS.push` carrying the row's id; the event handler still
re-checks permission, since anyone can push it. Focus moves to the first control in the dialog body when it opens,
stays inside the dialog, and returns to the control that opened it on close.
The dialog header is a plain title bar; the window-control dots, glow border
and scanlines of the GoodIssues modal are intentionally left out here.

`popover/1` is the browser's own popover (`popover="auto"`): its trigger is
an `outline` `<.button>` unless the `:trigger` slot names another variant,
and it opens a `base-200` panel with a `--line` border, 2px radius and a menu
shadow, with an optional `:title` (styled as a section heading) and muted
`:description`. It opens and closes on the client (Escape and a click
outside close it) and sits above everything. The `.Popover` hook places it
on its `side` (`align` along it), flips it when there isn't room, keeps it
inside the viewport, and points a small arrow at the trigger. Close it with
`hide_popover/2` or a `"ui:popover"` push event. `for` lets one panel serve
many controls. `on_open` and `on_close` push events so the server can load
content only while it is open. A trigger with `refused` stays focusable but
reads as disabled, is described by the reason, and opens nothing. Use
`menu/1` for lists of links and `editor_dialog/1` for anything that needs
the page's full attention.

`menu/1` is a `popover/1` without an arrow, opened from a quiet trigger
(`<id>-trigger`). Opening it focuses the current item (`aria-current`) or
the first; arrow keys, Home, End and typeahead move between `menu-item`s,
choosing one closes it, and focus returns to the trigger.

`sheet/1` follows the dialog rules above: rendered conditionally, closed by
`on_cancel`, with the same focus handling and title bar. Its body scrolls
and its `:footer` stays in view.

`split_button/1` joins a small `outline` main button to a "…" button with a
muted `--line` border and shared corners. The main button takes `id` and the
caller's attributes, such as `phx-click`, and acts in one click with no
confirmation. The "…" button, named by `menu_label`, opens a `popover/1`
(`<id>-menu`, no arrow, aligned to its end) holding `menu-item` buttons from
the `:menu` slot; each closes it with `hide_popover/2`. Use it when the main
action is common and safe to repeat, and its variants (a note, a choice)
need a dialog or more input.

`tabs/1` switches panels in the browser with no server event: each
`:tab` slot is a tab and its panel, and `selected` names the one shown
first. Tabs are monospace labels on a `--line` rule; the selected tab
gets a 2px `primary` underline. Only the selected tab is in the tab
order, and the arrow keys, Home and End move between tabs. When a section
needs its own URL, link to it with `patch` instead of using tabs.

`approval_card/1` and `secret_card/1` are for turn-level prompts that live
inside a conversation thread so the user can read the surrounding context
while deciding or supplying a credential; keep `confirm_dialog/1` for
page-level destructive confirmations outside a thread. Once resolved, both
collapse to a compact single-row summary (`secret_card/1` never echoes the
submitted secret back into the DOM).

Shared components own presentation, while their callers own resource state,
permissions, URLs, and event handling.

## Writing

- Name things as the person using them would: "API keys", "Read only", not
  internal type names.
- Brand marks use the product's two-letter initials (`GB`) in `.brand-mark`.
- A button says what it does and keeps that name through the flow: "Create
  key" opens a dialog whose confirm button is "Create key".
- Errors say what went wrong and what to do next. They do not apologize.
- An empty state says what is missing and offers the action that fills it.
- Number steps only when the order matters.

## Interaction and accessibility

- Preserve visible keyboard focus: a 2px primary outline with a 2px offset on
  every interactive element. Never use `outline-none` without another
  visible ring.
- Every page starts with a "Skip to main content" link to `<main id="main">`.
  The root layout renders the link; each layout owns its `<main>`.
- Every page works at 400px wide without horizontal page scroll.
- Hover styles go only on things that can be clicked.
- Give icon-only actions an accessible name. Name repeated row actions after
  their row ("Revoke Production worker").
- Use short color and border transitions of 80–150ms. Do not add ambient
  animation; the reduced-motion rule in `app.css` must keep working. The
  only looping motion is a loading or active-stream state: the skeleton's
  slow pulse, the sweep of a progress bar with no value, and the blinking
  caret of a streaming bubble (which falls back to a steady solid block
  under reduced motion).
- The closed mobile drawer is hidden from the tab order; opening it moves
  focus into it and Escape closes it.
- Keep feedback specific: identify errors, show saving states with
  `phx-disable-with`, and prevent duplicate submissions.

## Before completing a UI change

1. Read this guide and the relevant pattern modules before choosing styles.
   Place any new component by "Where a component goes".
2. Match a comparable existing screen; reuse its hierarchy and component
   variants.
3. Keep new shared CSS in `@layer components` so utility classes can override
   it. Follow [app/AGENTS.md](app/AGENTS.md) for Phoenix CSS and component
   conventions.
4. Inspect desktop and mobile, light and dark, and system theme behavior.
   Check long content, empty states, validation, and keyboard focus where the
   change affects them. In development the Tidewave toolbar sits over the
   foot of the sidebar; move or hide it to see the account switcher.
5. Run `mix precommit` from `app/`. It includes the two guards in
   `app/apps/goodbase_web/test/goodbase_web/design/`: `contrast_test.exs` reads the theme
   tokens and fails when a text or focus pairing drops below AA, and
   `visual_system_test.exs` fails on hex or palette colors and on
   hand-written `btn`, `badge`, `modal`, `alert` or `data-confirm` markup.
   The guards scan the upstream web app only; a user app keeps to the same
   rules by review, or by copying the guards into its own tests. For visual
   work, inspect the rendered result as well as the code (the
   `verify-goodbase` skill drives the running app), and report any
   verification limits.
6. Update this guide when an approved change alters the shared design system.
   A one-off implementation must not silently redefine the app's style.
