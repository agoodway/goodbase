# Configurable tables and saved views: design

## Intent

Members of an account should be able to choose and order a list's columns, sort it, filter it with LiveFilter, and save that setup as a named view, for themselves or, with permission, for the whole account. goodcases built this for its cases workspace (`GC.Views`, `GCWeb.ViewState`, `GCWeb.ViewComponents`). Bring the same model into goodbase as an upstream feature that any list page, upstream or in a user app, adopts by declaring a page type, with no schema change and no edit to upstream files.

## Goals

- A `saved_views` table and a `GoodBase.Views` context: personal and account views, each holding filters, ordered columns and a sort for one page type.
- A `GoodBase.Views.Page` behaviour, with defaults through `use`, so a new page type is one small module plus one config line.
- Page types registered from config, `config :goodbase, GoodBase.Views, pages: [...]`, the way notification sources and permission features are.
- Shared UI in a pattern module, `GoodBaseWeb.Components.Views`: the views sidebar, the view bar (name, Modified, Save, Save as, Reset), the save dialog, Manage views, and the column picker.
- `<.table>` gains sortable column headers as a variant.
- A `views:manage` permission (new upstream feature `Views`), granted to the seeded Admin role by a data migration.
- One upstream reference page adopting it: the account members list (`AccountUsersLive`), with a LiveFilter bar, column choice, sort and views.
- A "Saved views" section in `app/AGENTS.md` and the README.

## Non-goals

- Sharing a view with a subset of members (teams, roles). Personal or account only.
- Views on admin pages: they have no account, and views belong to one.
- Per-column width, pinning, or grouping.
- Saving pagination or row selection.

## Anti-goals

- `apps/goodbase` depending on `livefilter` or any web library. The core holds filters as the URL's string params; the web layer owns LiveFilter.
- A stale view (deleted column, removed filter, a record that's gone) crashing a page. Loading is tolerant.
- One member seeing or changing another member's personal view, superadmins and impersonators included (an impersonator sees the target's).

## What carries over from goodcases, and what doesn't

goodcases solved the hard parts and the model is sound: page types in code, strict save and tolerant load, personal and account ownership, per-group limits with advisory locks, reorder that refuses a stale list, and PubSub so open sidebars update. Those carry over as they are.

goodcases also carries cost that goodbase should not copy:

| goodcases | goodbase |
|---|---|
| 12 required `Page` callbacks plus 12 `ViewState` callbacks on the LiveView side | 6 required page callbacks; the rest default through `use GoodBase.Views.Page`; one `GoodBaseWeb.ViewState` module with no callbacks |
| Built-in views that fix filters and are "modified" by rules per page | Built-in views are constant definitions the page declares; modified means "differs from the definition", one rule for all |
| A patient-detail guard on names and filters | Generic name rules only (trimmed, 1 to 80 characters, no control or invisible characters, unique ignoring case) |
| Registered page map hard-coded in `GC.Views` | Registered from config, upstream reference page always present |

## Design

### Data

`saved_views` follows goodcases' migration: `account_id` (cascade), `user_id` (nil for an account view, cascade), `page`, `name`, `position`, `filters` (jsonb object of string to string), `columns` (text array, 1 to 20), `sort`, `created_by_id`, `updated_by_id`, timestamps. Unique lower(name) per account and page for account views, and per account, page and user for personal ones. Check constraints mirror the changeset.

### Page types

```elixir
defmodule MyApp.Views.Pages.Orders do
  use GoodBase.Views.Page

  def key, do: "orders"
  def permission, do: "orders:view"
  def filters, do: [{"status", {:pattern, ~r/\Aeq\.(open|paid)\z/}}, {"customer_id", :uuid}]
  def columns, do: ~w(number customer total status placed)
  def default_columns, do: ~w(number customer total status)
  def sorts, do: ~w(placed.desc placed.asc total.desc)
end
```

Optional callbacks, with defaults: `required_columns/0` (none), `built_in_views/0` (one "All" view of the defaults), `validate_refs/2` (`:ok`; a page whose filters name records checks they are the account's), `resolve/2` (drop unknown parts; a page drops records that no longer exist). Filter value types are goodcases' `Param` types: `:boolean`, `:uuid`, `{:order, fields}`, `{:integer, min, max}`, `{:pattern, regex}`. The allowlist is the same one the LiveView uses to read its URL, so a URL and a saved view accept the same values.

`GoodBase.Views.Catalog.validate!/0` raises at start for a duplicate key, a key outside `^[a-z][a-z_]{0,62}$`, or a permission outside the catalog, as notification sources do.

### Context

`GoodBase.Views`: `list_views/2`, `get_view/3`, `resolve/2`, `create_view/3`, `update_view/3`, `delete_view/2`, `reorder_views/4`, `subscribe/2`. Writes run in `Authorization.permission_transaction/3` for the page's permission, take the group's advisory lock, and broadcast `{:views_changed, page}` after commit. Account views also need `views:manage` (`{:error, :forbidden}`). Limits: 50 personal views per user and page, 100 account views per page. A user's personal views leave with their membership. Create, update and delete of an account view are audited (`view.created`, `view.updated`, `view.deleted`); personal views are not.

### URL state

`GoodBaseWeb.ViewState` keeps the state in the URL, as LiveFilter already does: `view=<built-in key or id>`, the filter params, `cols=a,b,c` and `sort=field.dir`. An unmodified saved view's URL names only the view. Changing anything keeps the view selected, marks it Modified, and writes the full state to the URL, so a modified view can still be shared. A state equal to the view's definition is its plain URL again. The LiveView calls `ViewState.load/3` in `handle_params` and gets back filters for `LiveFilter.from_params/2`, columns, sort, `modified?`, and what was dropped, which the page shows as a notice.

### UI

`GoodBaseWeb.Components.Views` (pattern module, imported in `html_helpers/0`): `view_nav/1`, `view_bar/1`, `save_view_dialog/1` (built on `<.editor_dialog>`, "Just me" or "Everyone" for holders of `views:manage`), `manage_views/1`, `delete_view_dialog/1` (built on `<.confirm_dialog>`, shown before deleting an account view, saying every member loses it; a personal view deletes without asking), `column_picker/1` (checklist with move up and down, required columns locked, moves announced politely). `<.table>`'s `:col` slot takes an optional `sort` (current direction and patch target) and renders the header as a sort link with `aria-sort`. The LiveView renders columns with `:for` over `@columns` and a page-private cell function, as the cases workspace does.

### Reference page

`AccountUsersLive` gets page type `GoodBase.Views.Pages.Members` (`members:view`): filters on email and role, columns email (required), roles, joined and confirmed, sorts by email and joined. Users have no name or last-login field to show. It shows the view bar with the Views menu, Manage views and the column picker, and is the page `app/AGENTS.md` points to.

## Decisions made while planning

1. **Views live in a menu, not a sidebar.** The dashboard has no second sidebar, so a "Views" menu sits at the left of the view bar, above the LiveFilter bar. `view_nav/1` also renders as a list, so a user app can put it in a sidebar. (My call.)
2. **The column picker is a popover**, opened by a "Columns" button at the right of the view bar. (My call.)
3. **Sort is one string, `field.asc` or `field.desc`.** A page's `sorts/0` lists the allowed values, and the first is the default. Clicking a sortable header patches to the other direction of that field. (My call.)
4. **Built-in views are not stored and can't be renamed or deleted.** A page declares them in `built_in_views/0`; the default is one "All" view. (My call.)
5. **Only configured page keys are valid,** checked at start by `GoodBase.Views.Catalog.validate!/0`. (My call.)
6. **Only writes to shared views are audited** (`view.created`, `view.updated`, `view.deleted`, `view.reordered`), with the page and view id only, never the name or filters. Personal views are not audited. (My call.)
7. **No name guard beyond the generic rules.** goodcases' patient-detail guard is product-specific; an optional `validate_name/1` callback can come later if a user app needs one. (My call.)

## Left to the builder

- Whether the members page needs a sidebar or the views fit in a menu beside the filter bar. The dashboard layout has no second sidebar today.
- How the column picker opens (popover or dialog) within DESIGN.md's existing controls.
- The exact data migration that grants `views:manage` to Admin.
