# LiveFilter as the default list filter: design

## Intent

Every filtered listing in goodbase, and in apps built on it, should filter the same way: with [LiveFilter](https://github.com/agoodway/livefilter), a chip-style filter bar whose state lives in the URL as PostgREST-style params. Today the only filtered list, the debug log, has a hand-built form and hand-written param parsing. Set LiveFilter up, document it as the default, and convert the debug log as the reference.

## Goals

- `livefilter` installed in `apps/goodbase_web`, with its JS hooks and Tailwind classes wired.
- The debug log list filtered through `<LiveFilter.bar>`.
- A "Filtering lists" section in `app/AGENTS.md`.

## Non-goals

- LiveFilter's paginator or sorting. The debug log keeps its keyset "load more".
- Changes to `GoodBase.DebugLog.list/1` or anything in `apps/goodbase`.
- Keeping old filter URLs (`?level=error`) working.

## Anti-goals

- `apps/goodbase` depending on `livefilter`, a LiveView library.
- A hand-edited or stale filter URL crashing the page.

## Constraints

- `apps/goodbase_web` is upstream: the setup must also serve LiveViews in a user app without edits to upstream files.
- No npm. The hooks are imported from `deps/` through the existing esbuild `NODE_PATH`.
- `mix precommit` passes.

## Approaches

1. **LiveFilter owns the bar and the URL; the context keeps its query behind plain options (picked).** The LiveView parses params with `LiveFilter.from_params/2` and translates the filters into `DebugLog.list/1` options. This is how goodcases uses the library, and the core app stays free of web dependencies.
2. **Apply `LiveFilter.QueryBuilder` inside the context.** Less translation code per list, but `apps/goodbase` would depend on `livefilter` and so on `phoenix_live_view` and `daisy_ui_components`. Rejected.
3. **Expose a base query from the context and build the query in the LiveView.** Puts Repo access and query rules in the web layer. Rejected.

## Design

- **Dependency:** `{:livefilter, "~> 0.3.1"}` in `apps/goodbase_web/mix.exs`.
- **Assets:** import the hooks from `livefilter/priv/static/live_filter.js` in `assets/js/app.js` and spread them into the LiveSocket `hooks`; add `@source "../../../../deps/livefilter";` (the umbrella's `deps/`) to `assets/css/app.css`.
- **Debug log filters**, declared in `DebugLogLive.Index`:

  | Field | Config | URL example |
  |---|---|---|
  | `level` | `select`, `[:eq]`, always on, options `debug info warning error` | `level=eq.error` |
  | `event` | `select`, `[:eq]`, always on, options from `DebugLog.events/0` plus the selected value | `event=eq.my_app.a.stop` |
  | `account` | `text`, `[:eq]`, label "Account id" | `account=eq.<uuid>` |
  | `correlation` | `text`, `[:eq]`, label "Correlation id" | `correlation=eq.req-1` |
  | `from` | `datetime`, `[:gte]`, `query_field: :occurred_at`, 24-hour, label "From (UTC)" | `from=gte.2026-12-01T10:00:00Z` |
  | `to` | `datetime`, `[:lte]`, `query_field: :occurred_at`, 24-hour, label "To (UTC)" | `to=lte.2026-12-01T11:00:00Z` |

- **Flow:** `handle_params` calls `LiveFilter.from_params/2`, then `LiveFilter.init/3`, then loads the first page. `handle_info({:livefilter, :updated, params}, socket)` patches to `/admin/debug-log?<params>`. The bar renders with `theme={:neutral} variant={:neutral}`.
- **Translation:** a private function turns the filter list into `DebugLog.list/1` options. A filter with an empty value, an account that is not a UUID, or a time that does not parse is dropped; the rest still apply.
- **Entry page links** to "this account" and "this correlation" use the new param form.
- **Clear:** a "Clear" link to `/admin/debug-log`, shown when any filter has a value.
- **AGENTS.md:** use LiveFilter for any filtered list; declare a `filter_config/0`; parse in `handle_params`; patch on `{:livefilter, :updated, params}`; translate filters to context options, never query from the LiveView; drop bad values; the debug log is the reference.

## Left to the builder

- Whether the translation needs the filter's raw value normalised (LiveFilter's value shapes per type).
- Small CSS corrections if the neutral theme reads poorly on either theme.
