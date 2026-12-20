# Hooks benchmark

## Reproduce

From the repository root, use Bash, Git with both commits available, rsync, the project toolchain, populated `app/deps` and the local test PostgreSQL server (localhost:5432, postgres/postgres, database creation privileges and Goodbase extensions). To use a different populated cache, set `BENCH_CACHE` to the path of its `app` directory.

```sh
test/hooks_adoption/bench 57c4a28 > /tmp/hooks-results.txt
# Short smoke run against the current committed HEAD
BENCH_ROUNDS=3 test/hooks_adoption/bench
```

The runner archives the requested commit and the pinned control (`origin/master` at `b709c23`). Uncommitted app edits are excluded. Each has a private copy of dependencies and, if available, dependency builds. Goodbase itself compiles from source. The two measured commits have identical Mix lockfiles. Each run uses a fresh BEAM and a separate migrated UTC database, dropped on exit. For each common configuration the order is control, candidate, candidate, control. Two native runs follow on the candidate only.

## Workloads and interpretation

- **Empty** uses the core defaults. **Legacy** adds one named callback per site. **Native** registers one synchronous host handler per site through the candidate's normal provider configuration. Both registrations count calls in the caller and allow the operation without changing data. Compare native with legacy for equivalent callback counts. Master has no native API.
- **Dispatch** times `Scope.for_user/1`, `Policy.check/3` for an account owner and `Lifecycle.run_hooks/2` for account creation and member invitation. The scope and arguments are prepared outside the loop. Each sample averages 2,000 calls. Discard three warm-up batches and retain 31 per site. The benchmark checks results, callback counts and absence of caller SQL. Batch percentiles describe throughput variation, not individual call tails.
- **Writes** call `Accounts.invite_user_to_account/3` with a fresh email, no roles and real commits. Each batch starts with a fresh account and one owner. After five warm-ups per width, run 60 solo batches and 60 concurrent pairs. Each writer checks out its own unboxed connection before the start barrier. The test checks distinct PostgreSQL backend IDs, confirms blocking via `pg_blocking_pids` during the first paired warm-up, and orders writers by completion of the lock statement. The second writer sees an extra member. Compare like positions across revisions.
- **Instrumentation** uses monotonic time and caller-local Ecto query telemetry. Total includes the public call through return, including post-commit work, excluding fixture creation, checkout and barrier. Lock measures Ecto query time for the account `FOR NO KEY UPDATE`, including round trip and any wait. Held approximates time from lock-query completion to commit completion. Neither gives exact server lock timing. Statement counts exclude the verified BEGIN and COMMIT, background work and SQL internal to PostgreSQL functions. Each successful write must invoke the expected policy and invite callbacks and commit once. Unexpected errors or vetoes fail the run.
- **Output** reports nearest-rank p50/p95 in microseconds. `WRITE 1/1` is solo, `2/1` first and `2/2` second. The statements map gives SQL count → frequency. The tables below show the range across the two runs per configuration.

## Results on 2026-12-13

AMD Ryzen 9 7950X, Elixir 1.20.4 / OTP 28, four BEAM schedulers, PostgreSQL 18.6. Test environment with `GOODBASE_APPS=goodbase,goodbase_web`, starting only `:goodbase` and its dependencies. No optional apps, plugin activation, rules, durable handlers, external effects or deliberate vetoes. Other work ran on the host. For this run the archive and compile phase ran separately from the measurement loop using the same private directories. These are local measurements with warm code, test settings and shared hardware. They do not establish a production latency budget.

**Lifecycle dispatch regressed.** Comparing the arithmetic means of the two run medians, empty create and invite checks cost 5.4× and 5.8× as much. Legacy checks cost 3.6× and 4.6× as much. The absolute increase is about 1.0–1.4 µs per call. Both lifecycle paths now enter the dispatcher even without a handler. Legacy policy also rose from 0.39–0.45 to 0.64–0.79 µs. Empty policy retained a fast path. These are whole-revision comparisons, without profiling individual dispatcher stages.

**Write timing is noisier.** Empty solo p50 varied by 4.54 ms between control runs alone. The candidate's empty solo p95 reached 33.05 ms versus 31.63 ms for the slower control. For the second legacy writer, p95 was 34.42 vs 26.07 ms in the first comparison, then 30.89 vs 31.50 ms in reverse order. The second legacy writer's estimated hold p50 was higher in both comparisons. The empty paired runs went the other way. These results warrant a quieter repeat before attributing a write regression or improvement to hooks. Only three observations sit above each write p95.

**Query counts matched.** Across 1,800 measured invitations, all solo and first writers issued 15 statements and all second writers issued 17. All ten runs confirmed blocking during warm-up. Direct dispatch issued zero SQL. Native handlers also passed callback checks and added no SQL. Their runs came last as host load fell, so a lower write time cannot be credited to native dispatch. See the [per-run output](bench-results.txt) for order, frequencies and dispatch p95.

### Dispatch time in µs per call

| Registration | Revision | Scope p50 | Policy p50 | Create p50 | Invite p50 |
| --- | --- | ---: | ---: | ---: | ---: |
| empty | b709c23 | 0.266–0.326 | 0.283–0.367 | 0.267–0.271 | 0.287–0.295 |
| empty | 57c4a28 | 0.339–0.340 | 0.273–0.274 | 1.385–1.543 | 1.690–1.696 |
| legacy | b709c23 | 0.364–0.390 | 0.393–0.445 | 0.391–0.399 | 0.347–0.416 |
| legacy | 57c4a28 | 0.439–0.445 | 0.640–0.794 | 1.388–1.445 | 1.643–1.885 |
| native | 57c4a28 | 1.693–2.051 | 2.418–2.458 | 1.899–2.039 | 1.939–2.164 |

### Committed invitations in ms

| Registration | Revision | Writer | Total p50 | Total p95 | Lock p50 | Lock p95 | Held p50 | Held p95 |
| --- | --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| empty | b709c23 | Solo | 13.79–18.33 | 21.88–31.63 | 0.17–0.24 | 0.38–1.37 | 13.37–17.94 | 21.58–30.89 |
| empty | 57c4a28 | Solo | 15.30–15.87 | 28.78–33.05 | 0.18–0.21 | 0.39–0.64 | 14.89–15.65 | 28.35–32.40 |
| legacy | b709c23 | Solo | 15.17–16.33 | 22.47–28.55 | 0.18–0.20 | 0.69–0.75 | 14.71–15.61 | 22.02–27.65 |
| legacy | 57c4a28 | Solo | 13.78–14.40 | 20.31–21.06 | 0.16–0.17 | 0.29–0.29 | 13.51–14.04 | 19.81–20.77 |
| native | 57c4a28 | Solo | 12.27–14.98 | 17.26–24.16 | 0.16–0.16 | 0.22–0.36 | 11.96–14.67 | 16.94–23.77 |
| empty | b709c23 | First | 14.37–15.03 | 21.02–21.72 | 0.12–0.15 | 0.32–0.50 | 14.04–14.59 | 20.63–21.31 |
| empty | 57c4a28 | First | 11.24–12.67 | 15.31–18.86 | 0.13–0.14 | 0.27–0.33 | 10.85–12.24 | 14.78–18.03 |
| legacy | b709c23 | First | 9.93–11.87 | 12.35–19.28 | 0.10–0.10 | 0.16–0.21 | 9.72–11.62 | 12.08–19.09 |
| legacy | 57c4a28 | First | 10.85–12.69 | 15.03–15.41 | 0.11–0.12 | 0.20–0.22 | 10.56–12.18 | 14.53–14.77 |
| native | 57c4a28 | First | 9.47–9.53 | 11.77–11.94 | 0.09–0.10 | 0.18–0.18 | 9.22–9.29 | 11.55–11.71 |
| empty | b709c23 | Second | 30.33–33.34 | 40.57–46.21 | 14.26–14.81 | 20.94–21.61 | 15.75–17.11 | 21.72–24.55 |
| empty | 57c4a28 | Second | 23.36–26.11 | 36.15–36.17 | 11.11–12.59 | 15.18–18.07 | 11.83–13.38 | 18.43–20.53 |
| legacy | b709c23 | Second | 20.79–24.38 | 26.07–31.50 | 9.82–11.78 | 12.32–19.21 | 10.41–11.07 | 14.18–17.00 |
| legacy | 57c4a28 | Second | 22.31–23.98 | 30.89–34.42 | 10.73–12.32 | 14.70–15.02 | 11.58–11.77 | 16.29–19.84 |
| native | 57c4a28 | Second | 19.52–19.86 | 24.58–24.64 | 9.35–9.41 | 11.70–11.83 | 10.04–10.06 | 12.54–12.62 |
