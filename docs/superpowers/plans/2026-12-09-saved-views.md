# Configurable Tables and Saved Views Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Let members choose, order and sort a list's columns, filter it with LiveFilter, and save that setup as a named view, personal or shared with the account. Any list page, upstream or in a user app, adopts it by declaring a page type.

**Architecture:** A `saved_views` table and a `GoodBase.Views` context in `apps/goodbase`, modelled on goodcases' `GC.Views`. Page types implement `GoodBase.Views.Page` (`use` fills in the optional callbacks) and are listed under `config :goodbase, GoodBase.Views, pages: [...]`, after the upstream Members page type. `GoodBase.Views.Definition` validates strictly on save and tolerates stale parts on load. `apps/goodbase_web` adds `GoodBaseWeb.ViewState` (the URL state as pure functions), a `Views` pattern module of shared controls, a `sort` variant on `<.table>`, and adopts all of it on the account Users page.

**Tech Stack:** Elixir, Ecto, PostgreSQL, Phoenix 1.8 LiveView, LiveFilter, ExUnit, `Phoenix.LiveViewTest`.

**Spec:** `docs/superpowers/specs/2026-12-09-saved-views-design.md`. Read it first.

**Behaviour reference:** goodcases at `20900a2727876f278428de60b349e856f5c50d0e` (`git clone https://github.com/agoodway/goodcases`):

- `openspec/specs/saved-views/spec.md`: the requirements and scenarios.
- `app/lib/goodcases/views.ex`: ownership, permission transactions, advisory locks, limits, reorder, broadcasts. Take it closely.
- `app/lib/goodcases/views/definition.ex` and `param.ex`: take them almost verbatim.
- `app/lib/goodcases/views/saved_view.ex` and `priv/repo/migrations/20261112100000_create_saved_views.exs`: the schema and table.
- `app/lib/goodcases_web/view_state.ex`: the saved-view URL rules (`saved/4`, `canonical/3`, `same_definition?/5`).
- `app/lib/goodcases_web/components/view_components.ex`: the controls, their accessibility and the `aria-disabled` move buttons.
- Tests: `test/goodcases/views_test.exs`, `views_races_test.exs`, `views/saved_view_test.exs`, `test/goodcases_web/view_state_test.exs`, `components/view_components_test.exs`, `live/case_live/saved_views_live_test.exs`.

Leave out everything about PHI, `GC.Keys.PatientDetail`, case field filters (`field.*`), encrypted filters, relative date ranges, practices, organization users, open-work filters and the `Page` callbacks `validate_columns/1`, `validate_filters/1`, `normalize_filters/1` and `validate_sort/2`.

## Decisions this plan adds to the spec

Review these first. Task 11 adds them to the spec, each marked "(My call.)".

1. **Views live in a menu, not a sidebar.** The dashboard has no second sidebar. A "Views" `<.menu>` sits at the left of the view bar, above the LiveFilter bar, holding `view_nav/1`'s three groups and "Manage views". The components don't care where they sit, so a user app can render `view_nav/1` in a sidebar instead.
2. **The column picker is a `<.popover>`**, triggered by a "Columns" button at the right of the view bar.
3. **Sort is one string, `field.asc` or `field.desc`,** validated with `Param`'s `{:order, fields}` type. A page's `sorts/0` lists the allowed values, and the first is the default. Clicking a sortable header patches to the other direction of that field.
4. **Built-in views are not stored and can't be renamed or deleted.** A page declares them in `built_in_views/0` as `%{key, label, filters, columns, sort}`. The default is one "All" view with no filters, `default_columns/0` and the first sort.
5. **Only page keys from config are valid.** `GoodBase.Views.Catalog.validate!/0` runs in `GoodBase.Application.start/2`, after the permission catalog. It raises on a duplicate key, a bad key, a permission outside the catalog, `default_columns/0` not within `columns/0`, or an empty `sorts/0`.
6. **Account view writes are audited; personal ones are not.** Actions are `view.created`, `view.updated`, `view.deleted` and `view.reordered`, with metadata `page` and `view_id` only, never the name or filters.
7. **No name guard beyond the generic rules.** goodcases' patient-detail guard is product-specific. If a user app needs one, a later change can add an optional `validate_name/1` callback.

## Global constraints

- All Elixir paths are under `app/`. Run `mix` from `app/`.
- `apps/goodbase` and `apps/goodbase_web` are upstream apps: nothing product-specific, and no dependency on a user app. `apps/goodbase` does not depend on `livefilter`.
- Limits are module attributes in `GoodBase.Views`: `@personal_limit 50`, `@account_limit 100`. Columns are capped at 20 (`Definition.max_columns/0`).
- Refusals: `{:error, :unauthorized}` without the page's permission, `{:error, :forbidden}` for an account-view write without `views:manage`, `{:error, :not_found}` for another account's view or another user's personal view, and `{:error, :stale}` for a reorder that doesn't name the group's current ids exactly once each.
- Error messages name the setting, never the submitted value.
- While impersonating, views are the target's (`scope.user`). Audit entries name the real user, as `Audit.log/4` already does.
- Follow `DESIGN.md` and `app/AGENTS.md`. Build controls from `<.button>`, `<.menu>`, `<.popover>`, `<.editor_dialog>`, `<.confirm_dialog>` and `<.icon>`.
- Re-read each file before modifying it; other work may have landed since this plan.
- Do not commit. The owner commits.
- Finish with `mix precommit` passing, including the design tests in `apps/goodbase_web/test/goodbase_web/design/`.

## Review Focus

- **Privacy of personal views.** Another member, a holder of `views:manage` and a superadmin all get `:not_found` for someone else's personal view, on read and on every write. Pinned in Task 4.
- **Limits under concurrency.** Two concurrent creates at the limit leave exactly the limit. A concurrent reorder and delete leave positions contiguous or return `:stale`. Pinned in Task 5.
- **Strict save, tolerant load.** An unknown filter, value, column or sort fails on save and stores nothing. The same values in a stored row load without them and report what was dropped. Pinned in Task 3.
- **Records named in filters.** A filter naming another account's role fails on save. A deleted role loads as dropped. Pinned in Task 7.
- **Hand-edited URLs.** A `cols`, `sort` or `view` param that is unknown, repeated or malformed never crashes the page. It is repaired, and the URL is replaced with the repaired one. Pinned in Task 8.
- **Membership removal.** `Accounts.delete_account_member/2` deletes that user's personal views in the account in the same transaction, and broadcasts. Pinned in Task 4.
- **Forged events.** A member without `views:manage` who sends `save_view` with `owner=account`, or `delete_view` for an account view, changes nothing. Pinned in Task 10.

---

### Task 1: Permission

**Files:**
- Create: `apps/goodbase/lib/goodbase/authorization/features/views.ex`
- Modify: `apps/goodbase/lib/goodbase/authorization/catalog.ex` (append to `@upstream_features`)
- Create: `apps/goodbase/priv/repo/migrations/20261209130000_grant_views_manage.exs`
- Test: `apps/goodbase/test/goodbase/authorization/catalog_test.exs` (extend)

**Interfaces:**
- Feature key `"views"`, name `"Views"`, one permission: `%Permission{name: "views:manage", description: "Create, change and delete views shared with the account", default_roles: [:admin]}`.
- The migration follows `20261209102447_grant_members_impersonate.exs`: `grant_to_template_roles("admin", ["views:manage"])`, and `down` is `:ok`.

- [x] **Step 1:** Extend the catalog test: `"views:manage" in Catalog.template(:admin)` and not in `template(:member)`. Run it; it fails.
- [x] **Step 2:** Add the feature and the migration. Run `mix ecto.migrate` and the test; both pass. Run the `apps/goodbase` suite. Any test that lists the upstream features exactly needs the new one added, and nothing else.

---

### Task 2: Table and schema

**Files:**
- Create: `apps/goodbase/priv/repo/migrations/20261209130100_create_saved_views.exs`
- Create: `apps/goodbase/lib/goodbase/views/saved_view.ex`
- Test: `apps/goodbase/test/goodbase/views/saved_view_test.exs`

**Interfaces:**
- The table is goodcases' migration with `users` for both owner and audit columns: `account_id` (`:delete_all`), `user_id` (`:delete_all`, nullable), `page`, `name`, `position`, `filters` (`:map`, default `%{}`), `columns` (`{:array, :text}`), `sort`, `created_by_id` and `updated_by_id` (`:nilify_all`), `utc_datetime_usec` timestamps.
- The same check constraints (`page`, `name` 1 to 80, `position >= 0`, `filters` is an object, `columns` 1 to 20, `sort <> ''`), the two partial unique `lower(name)` indexes and the four plain indexes.
- `GoodBase.Views.SavedView.changeset/2` casts only `name`. `validate_name/1` trims, requires, checks length 1 to 80 in codepoints, refuses `\p{Cc}` and `\p{Cf}`, and declares every constraint and both unique indexes, with the message "is already used by another view".

- [x] **Step 1:** Write failing tests: a name that is only spaces, 81 characters, or holds a zero-width space fails on `name`. A name is stored trimmed. Inserting two account views named "Open" and "open" on one page is a changeset error, not a raise. A personal and an account view may share a name.
- [x] **Step 2:** Write the migration and schema. Run `mix ecto.migrate`, then the tests; they pass. Run `mix ecto.rollback && mix ecto.migrate` once.

---

### Task 3: Page behaviour, Param, Definition and catalog

**Files:**
- Create: `apps/goodbase/lib/goodbase/views/page.ex`, `views/param.ex`, `views/definition.ex`, `views/catalog.ex`
- Modify: `apps/goodbase/lib/goodbase/application.ex` (call `GoodBase.Views.Catalog.validate!()` after the permission catalog)
- Test: `apps/goodbase/test/goodbase/views/definition_test.exs`, `views/param_test.exs`, `views/catalog_test.exs`, and `apps/goodbase/test/support/fixtures/views_fixtures.ex` (a `Fixture` page type for tests)

**Interfaces:**
- `GoodBase.Views.Page` callbacks. Required: `key/0`, `permission/0`, `filters/0 :: Param.allow()`, `columns/0`, `default_columns/0`, `sorts/0`. Optional, defined by `use GoodBase.Views.Page` and overridable: `required_columns/0` (`[]`), `built_in_views/0` (one `%{key: "all", label: "All", filters: %{}, columns: default_columns(), sort: hd(sorts())}`), `validate_refs/2` (`:ok`), `resolve/2` (`Definition.tolerate/2`).
- `GoodBase.Views.Param`: goodcases' module unchanged (`valid?/2`, `allowed?/3`).
- `GoodBase.Views.Definition`: `cast/4`, `tolerate/2`, `tolerate_columns/2`, `max_columns/0`, `filter_name/1`, taken from goodcases without the page-specific validate and normalize hooks. Sort is checked as `sort in page.sorts()`.
- `GoodBase.Views.Catalog`: `pages/0` (upstream `GoodBase.Views.Pages.Members`, then the configured ones), `fetch(key) :: {:ok, module()} | :error`, and `validate!/0` as Decision 5 describes.

- [x] **Step 1:** Port goodcases' `definition_test.exs` and `param_test.exs` cases against the fixture page, leaving out the PHI and date-range cases. Add catalog tests: a configured duplicate key, a key `"Bad Key"`, and an unknown permission each raise in `validate!/0`. Run them; they fail.
- [x] **Step 2:** Write the modules. For this task, the Members page type is a stub with the right key and permission; Task 7 fills it in. Run the tests; they pass.

---

### Task 4: Context: read, create, update, delete

**Files:**
- Create: `apps/goodbase/lib/goodbase/views.ex`
- Modify: `apps/goodbase/lib/goodbase/accounts.ex` (`delete_account_member/2` calls `Views.delete_personal_views/2` in its transaction, then `Views.broadcast_personal/3` after commit)
- Test: `apps/goodbase/test/goodbase/views_test.exs`

**Interfaces:**
- `list_views(scope, page_key) :: {:ok, %{account: [SavedView.t()], personal: [SavedView.t()]}} | {:error, error}`, each group ordered by `position`.
- `get_view/3`, `resolve/2 :: {definition, dropped}`, `dropped?/1`.
- `create_view(scope, page_key, %{"name", "owner" => "personal" | "account", "filters", "columns", "sort"})`, `update_view(scope, id, attrs)` (name, definition or both), `delete_view(scope, id)`.
- `subscribe/2`, `account_topic/2`, `personal_topic/3`, `delete_personal_views/2`, `broadcast_personal/3`, as in goodcases. Broadcast on `GoodBase.PubSub`.
- Every write goes through `Authorization.permission_transaction/3` for the page's permission. Account views also re-check `views:manage` inside it. A new view goes last in its group. Account-view writes call `Audit.log/4` (Decision 6).

- [x] **Step 1:** Port goodcases' `views_test.exs` ownership, visibility, management, name, strict-save and tolerant-load cases against the fixture page. Add one for membership removal and one for impersonation, where the target's personal views are listed. Run them; they fail.
- [x] **Step 2:** Write the context. Run the tests and the `apps/goodbase` suite; they pass.

---

### Task 5: Context: reorder, limits and races

**Files:**
- Modify: `apps/goodbase/lib/goodbase/views.ex`
- Test: `apps/goodbase/test/goodbase/views_races_test.exs` (`async: false`)

**Interfaces:**
- `reorder_views(scope, page_key, :personal | :account, ids) :: {:ok, [SavedView.t()]} | {:error, write_error}`.
- Each group mutation takes `pg_advisory_xact_lock` on a key derived from `{account_id, page, user_id | nil}` before reading the group. Creating beyond `@personal_limit` or `@account_limit` fails on `name`, saying the limit.

- [x] **Step 1:** Port goodcases' `views_races_test.exs`: concurrent creates at the limit, reorder against a concurrent delete (`:stale`), and reorder with a foreign, repeated or missing id. Run them; they fail.
- [x] **Step 2:** Add the locks, limits and reorder. Run the tests; they pass.

---

### Task 6: `<.table>` sort variant

**Files:**
- Modify: `apps/goodbase_web/lib/goodbase_web/components/data.ex`, `apps/goodbase_web/assets/css/app.css` (under the Data heading)
- Modify: `apps/goodbase_web/lib/goodbase_web/live/admin/components_live.ex` (add a sortable example)
- Test: `apps/goodbase_web/test/goodbase_web/components/data_test.exs` (extend or create)

**Interfaces:**
- The `:col` slot gains `attr :sort, :map`, as `%{direction: :asc | :desc | nil, patch: String.t()}`. With `sort`, the header renders a `<.link patch>` labelled by the column, with an up or down icon for the current direction. The `<th>` carries `aria-sort="ascending" | "descending" | "none"`. Without `sort`, headers render as today.

- [x] **Step 1:** Write failing tests: a sorted column has `aria-sort="ascending"` and a link to its patch. An unsorted sortable column has `aria-sort="none"`. A column without `sort` has no link.
- [x] **Step 2:** Implement it. Run the tests and the design tests. Open `/admin/components` in a browser and screenshot the sortable example in both themes.

---

### Task 7: Members page type

**Files:**
- Modify: `apps/goodbase/lib/goodbase/views/pages/members.ex` (replace the stub)
- Modify: `apps/goodbase/lib/goodbase/accounts.ex` (`list_account_members/2` gains options `email:`, `role_id:` and `sort:`, keeping `/1`)
- Test: `apps/goodbase/test/goodbase/views/pages/members_test.exs`, `apps/goodbase/test/goodbase/account_members_test.exs` (extend)

**Interfaces:**
- Key `"members"`, permission `"members:view"`.
- Filters: `{"email", {:pattern, ~r/\A(eq|ilike)\.[^\x00-\x1f]{1,254}\z/}}` and `{"role", :uuid}`.
- Columns `~w(email roles joined confirmed)`, required `["email"]`, default `~w(email roles joined)`.
- Sorts `~w(email.asc email.desc joined.desc joined.asc)`.
- `validate_refs/2` checks that `role` names one of the scope account's roles. `resolve/2` drops a role that no longer exists.

- [x] **Step 1:** Write failing tests: a role of another account fails on `filters` (and the error's `filter` option is `"role"`). A deleted role resolves as dropped. `list_account_members/2` filters by email (case-insensitive contains) and role, and sorts both ways.
- [x] **Step 2:** Implement it. Run the tests; they pass.

---

### Task 8: `GoodBaseWeb.ViewState`

**Files:**
- Create: `apps/goodbase_web/lib/goodbase_web/view_state.ex`
- Test: `apps/goodbase_web/test/goodbase_web/view_state_test.exs`

**Interfaces:**
- `load(page, params, saved_view_or_nil) :: %{view: {:built_in, key} | {:saved, id}, filters: params, columns: [String.t()], sort: String.t(), modified?: boolean(), dropped: dropped, replace: params | nil}`. The view comes from `view`, then the filters (only the page's allowlist), `cols` and `sort`. An unmodified saved view's URL is `view=<id>` alone. A modified one carries `edited=1` and its full state. `replace` is set when the URL needed repair.
- `params(state, changes) :: params` gives the URL for a change (filters from LiveFilter, a column move, a sort click, picking a view). A state equal to its view's definition drops back to the plain view URL.
- `definition(state) :: definition` gives what Save and Save as store.

- [x] **Step 1:** Port the saved-view cases of goodcases' `view_state_test.exs`. Add cases for `cols` and `sort` that are unknown, repeated, empty, or a list (`cols[]=x`), and for a `view` that is not a UUID or not the member's. Run them; they fail.
- [x] **Step 2:** Implement it. Run the tests; they pass.

---

### Task 9: `Views` pattern module

**Files:**
- Create: `apps/goodbase_web/lib/goodbase_web/components/views.ex`
- Modify: `apps/goodbase_web/lib/goodbase_web.ex` (import it in `html_helpers/0`), `assets/css/app.css` (a Views heading), `DESIGN.md` (list it with the pattern modules)
- Modify: `apps/goodbase_web/lib/goodbase_web/live/admin/components_live.ex` (an example of each)
- Test: `apps/goodbase_web/test/goodbase_web/components/views_test.exs`

**Interfaces:**
- `view_nav/1`: `id`, `built_in`, `account`, `personal`, and `on_new`. Each view is `%{id, label, patch, current}`. An empty group is left out, and the current view has `aria-current="page"`.
- `view_bar/1`: `id`, `name`, `modified`, `savable`, `built_in`, `on_save`, `on_save_as`, `on_reset`, with a `:views` slot (the menu) and an `:actions` slot (Columns).
- `save_view_dialog/1`: on `<.editor_dialog>`, with `form`, `title`, `show_owner` ("Just me" or "Everyone"), `on_submit` and `on_cancel`.
- `manage_views/1`: rename, move up and down within a group, delete, with a polite live region.
- `delete_view_dialog/1`: on `<.confirm_dialog>`, with `name`, `on_confirm` and `on_cancel`. The body says every member of the account loses the view.
- `column_picker/1`: `options` as `{key, label}`, `columns`, `required`, `on_toggle`, `on_move`, `announcement`. Required columns are checked and locked.
- None of these components names a page type or renders a filter value. Move buttons that can't move stay focusable and use `aria-disabled`.

- [x] **Step 1:** Port goodcases' `view_components_test.exs`, adapted to these attrs, and add one for `delete_view_dialog/1`. Run them; they fail.
- [x] **Step 2:** Implement the module from the shared components. Run the tests and the design tests. Screenshot each example on `/admin/components` in both themes and check it against `DESIGN.md`.

---

### Task 10: Adopt on the account Users page

**Files:**
- Modify: `apps/goodbase_web/lib/goodbase_web/live/account_users_live.ex`
- Test: `apps/goodbase_web/test/goodbase_web/live/account_users_live_test.exs` (extend), `apps/goodbase_web/test/goodbase_web/live/account_users_views_live_test.exs` (new)

**Behaviour:**
- `handle_params` runs `ViewState.load/3`, then LiveFilter (`filter_config` with `email` text, `[:ilike, :eq]`, `mode: :command`, and `role` select, `[:eq]`, options from the account's roles), then `Accounts.list_account_members/2` with the translated options, as `app/AGENTS.md`'s "Filtering lists" says.
- The view bar sits above the filter bar: the Views menu (Decision 1) on the left, the name and Modified badge, Save, Save as and Reset, and Columns (Decision 2) on the right. Save is shown for the member's own personal views, and for account views to holders of `views:manage`.
- Columns render with `:for` over `@columns` and a private `member_cell/1`. Email and Joined headers sort.
- `{:livefilter, :updated, params}`, column toggles and moves, sort clicks and view picks all `push_patch` to `ViewState.params/2`.
- The page subscribes with `Views.subscribe/2` and reloads the list on `{:views_changed, "members"}`.
- Deleting an account view opens `delete_view_dialog/1`. A personal view deletes at once.
- A view that loaded with dropped parts shows a `<.notice>` that names what was left out.
- Existing behaviour (Add User, Edit roles, Remove, Impersonate) is unchanged.

- [x] **Step 1:** Write failing LiveView tests:
  - Save a personal view, reload, open it and see its columns and filter.
  - A member without `views:manage` sees no "Everyone" option, and a forged `owner=account` save changes nothing.
  - Delete an account view through the dialog.
  - A second member's session sees an account view appear without reloading.
  - A `cols=bogus,email,email` URL is replaced with a repaired one.
  - A view filtered by a deleted role shows the notice.
- [x] **Step 2:** Implement it. Run the tests and the existing Users page tests; all pass.
- [x] **Step 3:** Use the `verify-goodbase` skill to drive the page in a browser. Save a personal view and an account view, reorder, rename, delete, change columns and sort, and share a modified URL in a second session. Save screenshots of the default, modified, picker-open and delete-dialog states under `.verify/goodbase/`.

---

### Task 11: Docs

**Files:**
- Modify: `app/AGENTS.md` (a "Saved views" section after "Filtering lists"), `app/README.md` (a "Saved views" section after "Feature flags", with a worked example), the spec (add this plan's Decisions, each marked "(My call.)")

`app/AGENTS.md` says:
- Adopt views on a list by writing a page type with `use GoodBase.Views.Page` and listing it under `config :goodbase, GoodBase.Views, pages: [...]`.
- Its `filters/0` is the same allowlist the LiveView reads from the URL.
- Write `validate_refs/2` and `resolve/2` when a filter names records.
- Load state with `GoodBaseWeb.ViewState.load/3` in `handle_params`.
- Render the controls from `GoodBaseWeb.Components.Views`.
- Never query from the LiveView.
- `AccountUsersLive` is the reference.

The README example adds an `orders` page type in a user app.

- [x] **Step 1:** Write the docs.

---

### Task 12: Final gate

- [x] **Step 1:** Run `mix precommit` from `app/`. Fix anything it reports.
- [x] **Step 2:** Run `mix ecto.reset` and open the Users page as a seeded Admin and a seeded Member, to confirm `views:manage` reaches Admin only.
