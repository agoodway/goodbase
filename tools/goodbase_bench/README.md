# Goodbase benchmarks

`just bench` measures what synchronous instrumentation costs the caller, without a database. From the repository root, prepare the umbrella's test dependencies and the separate benchmark tool:

```sh
(cd app && unset GOODBASE_EXCLUDE_APPS && MIX_ENV=test GOODBASE_APPS=all mix do deps.get + compile)
just bench setup       # locked development dependencies for the tool
just bench help
just bench             # core smoke run
just bench check       # fresh Runtime and collector smoke runs against the committed budget
```

Choose `core` for the operation wrapper without subscribers, `collector` for Observability, or `all` for those two together. The `collector` set measures each outcome with a catalog of 1 and of 32 observed operations, as inputs such as `valid_ok.operations_32`, with a new collector for each. The [Runtime profiles](#runtime-handlers) require `goodbase_runtime`. Use smoke runs to check correctness, not to rank timings.

Workers require GNU `timeout` or `gtimeout` (`brew install coreutils` on macOS). Each smoke worker has five minutes and each full worker has fifteen, followed by ten seconds to shut down before forced termination. A timeout exits with code 4.

## Compare two revisions

Run each revision on the same machine with the same workload. Use new filenames:

```sh
just bench core --full --out base.json
# After switching to the candidate:
just bench core --full --out candidate.json
just bench compare base.json candidate.json
```

`--out` names a JSON file relative to the repository root or an absolute path. Without it, the tool chooses a unique file under the user's benchmark state directory. Read the file directly for `checks`, `measurements`, `revision`, `environment` and `profile`. The old CLI and saved-run format are retired. Collect fresh results for both sides.

`revision` ends in `-dirty` when Git sees staged, unstaged or untracked changes under `app/` or `tools/goodbase_bench/`. This flags local edits without identifying their contents. Save reports outside those directories.

`compare` requires each profile's mandatory evidence, passing checks, matching check and measurement sets, and the same environment and profile, including smoke versus full. `environment.dependencies` records the verified measurement library versions. Rerun older reports that lack those versions. Deltas are candidate minus base. A percentage needs a positive base. Comparison does not enforce cost limits.

## Product code

An ordinary [product unit](../../app/AGENTS.md#add-a-unit-wrap-declare-tag-check) needs a behaviour test per outcome, not a benchmark. For example, with a checkout fixture that denies permission:

```elixir
@tag unit: "orders.checkout", outcome: :rejected
test "a rejected checkout stores no order", ctx do
  other_orders = Orders.list(ctx.other_account)
  run_unit(ctx, fn -> Orders.checkout(ctx.scope, attrs()) end)
  assert Orders.list(ctx.account) == []
  assert Orders.list(ctx.other_account) == other_orders
end
```

`run_unit` reports queries even without `max_queries`. That limit is optional for products and plugins. If pricing looks slow, for example, put a separate script in `app/apps/shop/bench/pricing.exs` and run `MIX_ENV=test mix run apps/shop/bench/pricing.exs` from `app/`. Use your own pricing function and fixed inputs:

```elixir
items = List.duplicate(%{price_cents: 125, quantity: 2}, 100)
25_000 = Shop.Pricing.total_cents(items)
{us, :ok} = :timer.tc(fn ->
  Enum.each(1..10_000, fn _ -> 25_000 = Shop.Pricing.total_cents(items) end)
end)
IO.inspect(us, label: "10,000 totals (µs)")
```

## Runtime handlers

`just bench runtime --full` times five [handlers](workers/benchee/runtime_handlers.exs) during an invitation save. Read `query.minus.control`, for example, to subtract the same call to an empty handler. The worker finishes the save outside the timed call and checks the retained events and query content. Lost events, a breaker trip or missing evidence invalidate the result.

Handlers only stage events. The event buffer drains the save and expires the oldest one in `writer_commit`, then closes the save in `writer_seal`. Read both costs per save alongside the handler costs per call. Don't add percentiles. This measures one save at a time, not production backlog or throughput.

### Runtime handler budget

Only `just bench check` saves a `budget` object. Read `budget.verdict` (`pass`, `fail` or `error`) and `budget.exit_code` for the command result, `budget.failures` for reasons and `budget.points` for each measured value and limit. All functional `checks` can pass while costs exceed the budget. `compare` still shows those cost differences.

`just bench check --out check.json` measures and checks in one step. At 1, 10 and 32 captured units, each net handler and both writer passes must average no more than 10% above their [committed reductions baselines](priv/budgets/runtime_handlers.json). Averages include occasional ID pool refills that medians miss. Copies can cost few reductions, so net handler allocations at 10 and 32 must also stay within 10% above the same run's one-unit average. The check also runs the `collector` set: at 1 and 32 observed operations, the Observability collector's handler alone (`collector_handle_event_only`) and its net cost to the caller (`collector_attached.minus.collector_bare`) must average no more than 10% above one committed baseline each, so a lookup that grows with the catalog fails. The saved run adds the collector's checks and measurements. Rebaseline only when changing the pinned OTP version.

## Sparse and warm starts

`just bench runtime_sparse --full` pairs `callback_start_sparse` after a 20 ms pause with `callback_start_warm` in the same process. Only the start is timed. A fast start doesn't establish that the whole save stays within the breaker's limit. See [paced invitations](../../docs/runtime/production.md).

## Exit codes

`just bench` exits 0 on completion, 1 on a failed check, 2 on refusal, 3 when inconclusive and 4 on execution, cleanup or evidence errors.
