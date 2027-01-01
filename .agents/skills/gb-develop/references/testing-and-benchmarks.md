# Testing and benchmarks

Every change to core (`apps/goodbase`, `apps/goodbase_web`) or an optional app ships behaviour tests through the public context or LiveView. Code a person reaches through a page, an API route or a job is a unit and follows the four steps in [Add a unit](../../../../app/AGENTS.md#add-a-unit-wrap-declare-tag-check), the same as in a product. Code on a caller's path, such as a telemetry handler, also needs the checks below.

## Rules

- **Gate on counts, not times.** Compare full runs on one machine. Never assert a duration in ExUnit.
- **Missing evidence is a failure.** A benchmark that records lost events, a breaker trip or a skipped test fails the check, even when every assertion it ran passed.
- **Prove each test can fail.** Before committing a test, make the change it guards against once, such as storing nothing, one extra query or one extra handler call, watch the test fail, then revert it.
- **Keep handlers cheap and total.** Code in a `:telemetry` handler runs in the caller's process: no I/O, never raise into the caller, and stay inside its reductions budget.

## Units in upstream apps

- Declare a core unit in the app that owns its page, as [members.ex](../../../../app/apps/goodbase_web/lib/goodbase_web/features/members.ex) does, and register it in `app/config/config.exs` under `config :goodbase, :extra_feature_sources` with the app's own key. An optional app registers its source under its own key in the same config, so products' entries merge with it.
- Tag the tests in that app's `test/` as [members_test.exs](../../../../app/apps/goodbase_web/test/goodbase_web/features/members_test.exs) does: one `run_unit` test per declared outcome, each with a query budget, then assert the stored state.
- Products' tests depend on upstream units staying stable. Adding an operation inside a unit's call is safe, because `run_unit` ignores operations the unit doesn't list. Renaming a unit, an operation or a declared outcome, or changing an outcome's meaning without a new revision, breaks products' tags and mixes measurements. Bump the revision instead.
- `goodbase_web`'s test helper sets installed plugins aside, so its suite runs without their units. A check of the catalog a product ships reads them with `GoodBase.TestEnv.with_host_plugins/1`, as [catalog_check_test.exs](../../../../app/apps/goodbase_web/test/goodbase_web/features/catalog_check_test.exs) does.
- A change to `GoodBase.Instrumentation` itself, such as a new metadata field, needs a test that no caller input reaches subscribers: `refute inspect(metadata) =~` each email, name, picked ID and free text the operation receives. Operations only pass a constant name and options, so units need no such test.

## Query budgets

`max_queries` is optional in `run_unit`, for products and plugins. Upstream unit tests always pass it, as `run_unit(ctx, [max_queries: n], fun)`, because an extra query here reaches every product. For a callback that is not a unit, such as a hook handler, a worker tick or a PgFlow job, use `assert_query_budget(max, fun)` from `GoodBase.QueryBudget` ([query_budget.ex](../../../../app/apps/goodbase/test/support/query_budget.ex)), imported with `import GoodBase.QueryBudget`. Both count `[:goodbase, :repo, :query]` events from the test process and from every process that lists it in `$callers`, which covers LiveViews and LiveComponents driven by `Phoenix.LiveViewTest` and tasks the test starts. `begin` and `commit` count too. When the count is over `max`, the failure lists each query's source and operation.

- When you change a context function, find every page, API action and job that calls it with `rg`. Each one needs a budget, even when its own code is unchanged: a unit's `run_unit` test, or `assert_query_budget` for a caller that is not a unit.
- Set the budget to the count you measured, plus at most two. Raising it is a deliberate edit with the reason in the commit message.
- End a LiveView `fun` with `render(view)` so the messages the LiveView sent itself while saving count, and close or avoid other LiveViews on the same account during `fun`, since a LiveView that reloads on the save's broadcast adds its queries to the count.
- A PgFlow job or other process the test did not start is not counted. Budget each job in its own test.

## Synchronous telemetry handlers

An optional app that attaches a `:telemetry` handler, or runs any other code on the caller's path, adds cost to every caller. Runtime's production collector is the worked example: [`Callback.handle/4`](../../../../app/apps/goodbase_runtime/lib/goodbase/runtime/production/collector/callback.ex) catches every error and returns `:ok`, and [runtime_handlers.exs](../../../../tools/goodbase_bench/workers/benchee/runtime_handlers.exs) times each handler against an empty-handler control.

Such code needs:

- An ExUnit test that feeds the handler input it cannot process and asserts the caller's own result and later events are unchanged.
- A scenario with an empty-handler control. Verify the full result outside the timed call. Fail on lost events or a breaker trip.
- A reductions budget per handler. For Runtime, run `just bench setup` then `just bench check` from the root. It measures afresh and fails above the [committed limits](../../../../tools/goodbase_bench/README.md#runtime-handler-budget). For a browser workload, use the [replay driver](../../../../docs/runtime/README.md#replay-a-liveview-workload-locally).
- One run at the smallest and one at the largest size of any configuration the handler reads, with allocations compared as well as reductions. An ETS or message copy grows with the value it copies and adds almost no reductions. Store what one event needs under its own key instead of copying the whole configuration.
- A budget entry for the writer or background process that finishes the handler's work, like `writer_commit` and `writer_seal`. Moving work out of a handler then cannot hide it.

Reduction counts change with OTP. Rebaseline in the pull request that changes the pinned OTP version, and in no other.
