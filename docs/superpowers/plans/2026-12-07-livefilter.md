# LiveFilter Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Install LiveFilter in the web app, filter the debug log list through it, and document it as the default way to filter lists.

**Architecture:** LiveFilter owns the filter bar and the URL params in `apps/goodbase_web`. The LiveView translates parsed filters into the existing `GoodBase.DebugLog.list/1` options; the context and its keyset paging do not change.

**Tech Stack:** `livefilter` 0.3.1 (Hex), Phoenix LiveView 1.x, esbuild and Tailwind v4 via Mix, `Phoenix.LiveViewTest`.

**Spec:** `docs/superpowers/specs/2026-12-07-livefilter-design.md`. The filter table there fixes every field, operator, label and URL form.

## Global Constraints

- All paths are under `app/`. Run commands from `app/`.
- Nothing in `apps/goodbase` changes. It must not depend on `livefilter`.
- No npm, no external script tag. Hooks come from `deps/livefilter` through the esbuild `NODE_PATH` already in `config/config.exs`.
- A filter with an empty, malformed or unknown value is dropped; the page never raises on a URL.
- Keep the DOM ids existing tests and the verify recipe use where the element still exists: `#debug-log-entries`, `#debug-log-empty`, `#debug-log-clear`, `#load-more`, `#debug-log-account-link`, `#debug-log-correlation-link`. The bar sits in a wrapper with id `debug-log-filters`.
- Do not commit. Most of the tree is untracked and the owner commits.
- Finish with `mix precommit` passing.

## Review Focus

- A stale old-style URL (`?level=error`, `?from=2026-12-01T10:00`): the page loads and that filter is ignored. Pinned in Task 1.
- An operator the config does not allow (`?level=neq.error`, `?account=ilike.abc`): ignored, not applied as equality and not a crash. Pinned in Task 1.
- A value with a NUL byte or a non-UUID account: dropped, the other filters still apply. Pinned in Task 1.
- An event whose handler is no longer registered: still selectable and shown as selected. Pinned in Task 1.
- "Load more" after filtering: the next page keeps the filters. Existing test, adapted in Task 1.

---

### Task 1: Install LiveFilter and convert the debug log list

**Files:**
- Modify: `apps/goodbase_web/mix.exs` (deps), `mix.lock`
- Modify: `apps/goodbase_web/assets/js/app.js`, `apps/goodbase_web/assets/css/app.css`
- Modify: `apps/goodbase_web/lib/goodbase_web/live/admin/debug_log_live/index.ex`
- Modify: `apps/goodbase_web/test/goodbase_web/live/admin/debug_log_live_test.exs`

**Interfaces:**
- Produces URL params as in the spec table: `level=eq.<level>`, `event=eq.<name>`, `account=eq.<uuid>`, `correlation=eq.<id>`, `from=gte.<ISO8601 UTC>`, `to=lte.<ISO8601 UTC>`.

- [ ] **Step 1: Add the dependency and wire the assets**

`{:livefilter, "~> 0.3.1"}` in `apps/goodbase_web/mix.exs`; `mix deps.get`. In `app.js`: `import {hooks as liveFilterHooks} from "livefilter/priv/static/live_filter.js"` and spread into `hooks` beside the colocated hooks. In `app.css`, next to the other `@source` lines: `@source "../../../../deps/livefilter";`.

Run: `cd apps/goodbase_web && mix assets.build`
Expected: both bundles build with no "Could not resolve" error.

- [ ] **Step 2: Rewrite the index filter tests to the new behaviour (failing)**

In the `"index"` describe, change the URL of each existing filter test to the new param form and keep its assertions on which rows show:

- event: `?event=eq.my_app.a.stop`; level: `?level=eq.error`; account: `?account=eq.<id>`; correlation: `?correlation=eq.req-1`.
- from/to: `?from=gte.2026-12-01T10:00:00Z&to=lte.2026-12-01T12:00:00Z`.
- "bad filter values are ignored": each of `level=eq.loud`, `account=eq.not-a-uuid`, `from=gte.yesterday`, `to=lte.`, `event=eq.` with a `%00` in the value loads and lists every entry.
- "a bad filter is dropped and the others still apply": `?account=eq.not-a-uuid&level=eq.error`.
- New "old-style and disallowed-operator params are ignored": `?level=error`, `?level=neq.error`, `?account=ilike.abc`, `?from=2026-12-01T10:00` each load and list every entry.
- Replace "submitting the filter form puts the filters in the URL" with "a filter change patches the URL": `send(view.pid, {:livefilter, :updated, %{"level" => "eq.error"}})` then `assert_patch(view, "/admin/debug-log?level=eq.error")` and only the error row shows.
- "Clear removes the filters": from `?level=eq.error`, clicking `#debug-log-clear` patches to `/admin/debug-log`; `#debug-log-clear` is absent with no filters.
- "the event filter lists registered events and the current one": with `?event=eq.old.event.stop`, the rendered `#debug-log-filters` contains `old.event.stop`.
- "Load more keeps the filters": start from `?level=eq.error`.
- New "renders the filter bar": `#debug-log-filters` exists and contains the labels "Level" and "Event".

Run: `mix test apps/goodbase_web/test/goodbase_web/live/admin/debug_log_live_test.exs`
Expected: the changed tests FAIL (old param parsing ignores `eq.` values or the form is still there).

- [ ] **Step 3: Convert `DebugLogLive.Index`**

- `defp filter_config(selected_event)` returning the six configs of the spec table, in the table's order.
- `handle_params/3`: `{filters, _rest} = LiveFilter.from_params(params, config)`; `LiveFilter.init(socket, config, filters)`; assign `filtered?` (any filter with a usable value); `load_page(nil)`.
- `handle_info({:livefilter, :updated, params}, socket)`: `push_patch` to `~p"/admin/debug-log?#{params}"`.
- `defp list_options(filters) :: keyword()` replaces the old parse/`value` helpers. It keeps only a filter whose operator is the one the spec table names for its field, and applies the old value rules: level in the four levels, account a 36-character UUID, event and correlation without a NUL byte, from/to parsed as UTC datetimes (`since:` / `until:`).
- The event filter's selected value comes from the raw `event` param, so `filter_config/1` can add it to the options before parsing.
- Render: replace the `<.form id="debug-log-filters">` block with `<div id="debug-log-filters">` holding `<LiveFilter.bar filter={@livefilter} theme={:neutral} variant={:neutral} />` and the `#debug-log-clear` link (`:if={@filtered?}`, `patch={~p"/admin/debug-log"}`).
- Delete `handle_event("filter", ...)`, `@filters`, `form_values/1`, and the old parse helpers that nothing calls.

- [ ] **Step 4: Run the tests**

Run: `mix test apps/goodbase_web/test/goodbase_web/live/admin/debug_log_live_test.exs`
Expected: 0 failures in the `"index"` and `"access"` describes. The two `"show"` link tests may still fail; Task 2 owns them.

### Task 2: Entry page links, guidance, and the verify recipe

**Files:**
- Modify: `apps/goodbase_web/lib/goodbase_web/live/admin/debug_log_live/show.ex` (the two filter links)
- Modify: `apps/goodbase_web/test/goodbase_web/live/admin/debug_log_live_test.exs` (`"show"` describe)
- Modify: `AGENTS.md` in `app/` (new "Filtering lists" section, before "Admin section")
- Modify: `../.claude/skills/verify-goodbase/features/debug-log.md` (filter steps)

**Interfaces:**
- Consumes: the URL forms from Task 1.

- [ ] **Step 1: Update the two show-page link tests (failing)**

"the correlation link filters the index" expects `#debug-log-correlation-link` to navigate to `/admin/debug-log?correlation=eq.<id>`; "the account link filters the index" expects `/admin/debug-log?account=eq.<id>`. Each then asserts the index lists only the matching entry.

Run: `mix test apps/goodbase_web/test/goodbase_web/live/admin/debug_log_live_test.exs`
Expected: those two FAIL on the path.

- [ ] **Step 2: Change the links in `show.ex`**

`~p"/admin/debug-log?#{[account: "eq." <> @entry.account_id]}"` and the same for `correlation`.

Run the same command. Expected: 0 failures.

- [ ] **Step 3: Write the "Filtering lists" section**

It must say, in this order: use LiveFilter for every filtered list, never a hand-built filter form; declare the filters in a private `filter_config` in the LiveView; parse with `LiveFilter.from_params/2` and `LiveFilter.init/3` in `handle_params`; on `{:livefilter, :updated, params}` `push_patch` to the same path with those params; render `<LiveFilter.bar filter={@livefilter} theme={:neutral} variant={:neutral} />`; translate the filters into the context function's options and keep the query in the context, scoped as usual; drop a value that does not parse rather than raising; `GoodBaseWeb.Admin.DebugLogLive.Index` is the reference. Add that a user app's LiveViews need no asset setup: the hooks and classes are already in the upstream bundles.

- [ ] **Step 4: Update the verify recipe**

In `features/debug-log.md`, rewrite the "Filter that excludes", "Filter that includes", "Filter from the URL" and "Related entries" steps for the bar and the `eq.` URL forms, using selectors confirmed by driving the page in Step 5.

- [ ] **Step 5: Drive it in the browser**

Launch a verify instance. On `/admin/debug-log`: pick a level in the bar and see the URL and rows change; add the Correlation id filter and remove it; open an entry and follow its correlation link; load `?level=error` (old style) and see every entry. Check light and dark themes. Fix contrast or sizing in `app.css` only if a control is hard to read.

- [ ] **Step 6: Run the full gate**

Run: `mix precommit`
Expected: passes.
