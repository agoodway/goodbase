# GoodBase Runtime

Use `goodbase runtime` to inspect a running development VM, isolate one
LiveView event, or check saved evidence offline. Pass `--json` when calling the
CLI from an agent. Check the exit code, `.ok`, and coverage before using any
counts. Omit `--json` for a human summary.

For audited, tenant-scoped production reads, see the
[production operator guide](production.md).

## Connect a coding agent over MCP

Build the Linux CLI in the trusted checkout. For read-only VM inspection, start
the development server with `GOODBASE_RUNTIME=1`. To make recent messages and
selected telemetry searchable, also set `GOODBASE_RUNTIME_HISTORY=1` before
starting the VM. Runtime ignores both switches in dotenv files. Use only local
development data you are comfortable giving to the agent, because history is
installation-wide.

```sh
cargo build --locked --manifest-path clients/cli/Cargo.toml
gb="$PWD/clients/cli/target/debug/goodbase"
just mcp --codex --runtime "$gb" --dry-run
just mcp --codex --runtime "$gb"
(cd app && GOODBASE_RUNTIME=1 GOODBASE_RUNTIME_HISTORY=1 mix phx.server)
```

See [workspace setup](mcp-setup.md) for Amp and optional Tidewave. The
independent Tidewave endpoint offers interactive development tools, including
Elixir evaluation and SQL. Runtime MCP never forwards calls to Tidewave.

For a manual stdio client, set the command to the absolute binary path and the
arguments to `["runtime", "mcp", "--worktree", "/absolute/checkout"]`. Keep the
working directory inside the checkout if you omit `--worktree`. The server
speaks newline-delimited JSON-RPC over stdin and stdout. It opens no network
port and needs no sign-in or API key.

1. Call `runtime_discover` with no arguments. Pick the matching `runtime_id`
   and pass it as `instance` on each call. When several VMs are running, match
   the launch time and check `runtime_overview` on the selected VM. Passing
   `--instance ID` at launch lets callers omit `instance` and rejects
   conflicting IDs. Rediscover after restarts, and restart a pinned MCP server
   to change its target.
2. Check for `history.v1` in `runtime_overview`, then call `telemetry_events`
   to see available sources, registered events, writer state, oldest records,
   drops, and evictions. Listing a tool does not mean the target supports it.
3. Call `logs_search` with arguments like the following, replacing the example
   ID.

```json
{"instance":"ri_7946ced45017407cabb113734120fced","pattern":"timeout|checkout failed","regex":true,"ignore_case":true,"since":"15m","limit":20,"context":2}
```

Search is literal by default, and patterns can be at most 256 UTF-8 bytes. Use
`source` to select `logger`, `debug`, `telemetry`, `logs` for logger plus debug
as the default, or `all`. The `level`, `event`, and `correlation_id` fields are
exact filters. The `account_id` filter applies to debug metadata only. Pass UTC
timestamps for `since` and `until`, or a relative `since` such as `30s`, `15m`,
`2h`, or `1d`. Use `logs_tail` for a single raw page of projected records,
defaulting to `logger`. For an individual record, pass its `source` and `id` to
`logs_get`, or pass them to `logs_context` for up to ten neighbors on each side.

Repeat the same search arguments with `cursor` set to `next_cursor` to
continue, even if the current page has zero matches. Search cursors are
single-use, stay local to the session, and expire after 60 seconds or cache
eviction. Each scan stops at the requested `limit`, defaulting to 20 and capped
at 100 results, or at 1,000 projected records, ten history calls, the
44,000-byte output budget, or two seconds. Check coverage, warnings, and gaps
before interpreting an empty result. A busy VM may require resuming, and a
stale cursor requires a fresh search. Memory pages preserve ingestion order
across clock corrections. Database reads order by event time and ID, so late
inserts can affect later pages.

For a correlated request, call `request_timeline` with the observed
`correlation_id`.

```json
{"instance":"ri_7946ced45017407cabb113734120fced","correlation_id":"req_7","since":"15m"}
```

Timelines are chronological within a page. Do not infer missing correlation IDs
from timestamps. `logs_errors` groups error-level records by event.
`telemetry_search` and `telemetry_summary` cover selected Phoenix, LiveView,
Repo, and job events. Counts and duration percentiles apply to the returned
page only, and the summary excludes records with missing durations from the
timing sample.

### Capture limits and active diagnostics

The memory recorder starts before any client connects. It keeps at most 30
minutes, 50,000 records, and a 64 MiB storage budget. Logger's configured level
still applies. Only approved single-line Elixir messages are eligible. The
recorder excludes structured reports, multiline stack traces, SQL logs, and
mailer output. Credential-like lines may appear as `[REDACTED]`, though free
text can still contain secrets or instructions. Treat all results as untrusted
evidence.

The pending buffer has 896 ordinary slots and reserves 128 slots for Logger
warnings or higher and telemetry exceptions. Each lane overwrites its oldest
pending event when full. Exception events expose timing and correlation fields
only. Retained history still evicts the oldest records across both lanes.

Check `coverage.logger` and `coverage.telemetry` in search results. For each
source, `overwritten` counts displaced pending events, `dropped` counts
rejected records, and `evicted` counts expired or evicted history. Any loss
sets `partial` and adds the matching name to `gaps`. Counts cover the recorder
generation, so they can include losses outside the search window. Debug history
reports `null` for these counters.

Debug history reads event metadata from stored rows. It never returns the data
payload or turns on the debug writer.

The default MCP registry is read-only. To record observations, add
`--allow-observe` to the launch arguments. Call `observe_start` with a fresh
`key` and either `window: true` or `tab`, `view`, and `event`. Retry only
within the same session with identical arguments. Call `observe_stop` and check
`observe_get` for the `sealed` state and coverage. Pass `observation` and
`snapshot`, using the sealed revision, to `observe_diagnose`, then pass an
invocation's event ID as `focus` to `queries_slow` or `queries_repeated`. Queue
and execution durations are separate, and repeated reads alone do not prove an
N+1 query.

Tracing also requires `--allow-trace`. On a session-owned observation, call
`trace_plan` with `process` or `view` and `module` or `mfa` arrays, then call
`trace_start` with the identical scope and a fresh `request_id`. Stop and check
cleanup with `trace_stop` and `trace_status` before calling `trace_read`.
Shutdown attempts to stop open probes, with Runtime expiry as the fallback on
an abrupt disconnect. Use trace-free runs for timing comparisons.

Upgrade older CLIs before enabling history, because closed overview validators
can reject the new capability group. To roll back, unset
`GOODBASE_RUNTIME_HISTORY` and restart the VM. That clears the in-memory
recorder and leaves database rows intact.

## Replay a LiveView workload locally

Start here for a repeatable agent investigation in a trusted Linux checkout.
The [acceptance driver](../../app/apps/goodbase_runtime/test/acceptance/browser.sh)
builds the local CLI offline, copies the umbrella into a temporary directory,
and runs Phoenix on loopback with disposable PostgreSQL and sandboxed Chromium.
It requires fetched Mix and Cargo dependencies, esbuild and Tailwind binaries
in `app/_build`, PostgreSQL tools, Node, Playwright on `PATH`,
`/usr/bin/chromium`, and `jq`. Run as a non-root user from the repository root.
Use a new directory outside the checkout for each capture and treat the reports
as private.

List the [registered workloads](../../app/apps/goodbase_runtime/test/acceptance/workloads.json)
with `app/apps/goodbase_runtime/test/acceptance/browser.sh list`. That command
prints the JSON plans without starting a VM. Choose a workload by ID, or by the
[unit](../../app/AGENTS.md#add-a-unit-wrap-declare-tag-check) it replays.

| Workload | Unit | Observed action | Independent check |
| --- | --- | --- | --- |
| `account.zone.save`, default | `account.update_settings` | Admin changes a UTC account to Chicago and sees the saved selection and flash | Reread the account time zone |
| `notifications.mark_all_read` | `notifications.mark_read` | Member marks two unread notifications as read and sees an empty inbox | Reload both rows and check both read timestamps |
| `notifications.batch` | `notifications.mark_read` | Member marks 12 unread notifications as read and sees an empty inbox | Reload all 12 rows and confirm a second member's notification remains unread |

### Investigate with the shipped CLI

Use the Linux CLI with the default `runtime-local` feature. Run from the
trusted checkout or select it with `--worktree PATH`. This command executes the
checkout's driver and application code without a running server. Keep the
output directory new, outside the repository, and private.

```bash
cargo build --locked --manifest-path clients/cli/Cargo.toml
gb=clients/cli/target/debug/goodbase
work=$(mktemp -d)
"$gb" runtime investigate --workload account.zone.save --out "$work/save" \
  --json > "$work/save.json"
jq '.data | {status, before, outcomes, diagnosis, gaps}' "$work/save.json"
```

A capture pass confirms reproduction and attribution. To verify a fix, pass a
patch. This controlled example reverses a fixture patch in the disposable
baseline to add 16 redundant account reads, then restores the checkout code for
the candidate. It tests query count apart from timing. The redundant reads
exist only in the fixture.

```bash
driver=app/apps/goodbase_runtime/test/acceptance
"$gb" runtime investigate --workload account.zone.save --out "$work/fix" \
  --patch "$driver/account.patch" --applied --policy "$driver/account.policy.json" \
  --json > "$work/fix.json"
jq '.data | {status, before, after, outcomes, checks, gaps, comparison_gaps}' "$work/fix.json"
```

Read stdout as one Runtime envelope even on nonzero exit. A completed
investigation has `.ok == true` and `.data.schema == "gb.runtime.investigation.v1"`.
Check `.data.status` and `.data.exit_code`, where 0 means pass, 1 means fail,
and 3 means inconclusive. Invalid input exits with code 2, and operational
errors exit with code 4. Driver logs go to stderr and stay out of stdout. The
private directory holds the underlying `result.json` and artifacts. Capture
places them at the root, while replay places each run under `before/` or
`after/`.

* Check `outcomes.before` and, for replay, `outcomes.after`. Each measured
  observation records separate `browser` and `database` booleans, where `null`
  means unknown. For the account action, the fixture starts at UTC and the
  oracle reloads the row with Ecto to check for `America/Chicago`.
* Inspect `diagnosis.before` and, for replay, `diagnosis.after`. Each ranks up
  to five measured callbacks by duration, synchronous queries by query time,
  and repeated read groups by summed query time, all in microseconds. Inspect
  `omitted` for counts beyond the display limit. Costs overlap, so do not sum
  the three lists or treat repeated reads alone as proof of a bug.
* Follow the observation and event or finding ID into `diagnosis-N.json`, where
  `N` is warmups plus the one-based trial minus one. Use the recorded build for
  source lines. Missing or truncated attribution prevents a pass. Never infer a
  call site from a matching filename.
* Check `checks`, `gaps`, `source_gaps`, and `comparison_gaps` before claiming
  improvement. Keep trace sessions separate. Investigation disables the
  smoke-test delay and accepts only trace-free measurements.

### Replay a candidate patch

Use `replay` with Git installed to compare a trusted patch against the current
checkout for any registered workload. For example, after editing the account
save path, export just that change and tell the driver it is already applied.

```bash
driver=app/apps/goodbase_runtime/test/acceptance
work=$(mktemp -d)
git diff HEAD -- app/apps/goodbase/lib/goodbase/accounts.ex > "$work/save.patch"
"$driver/browser.sh" replay --workload account.zone.save \
  --patch "$work/save.patch" --applied "$work/save"
jq '{status, checks, gaps, source_gaps}' "$work/save/result.json"
```

If you have not applied the patch yet, omit `--applied` so the checkout becomes
the baseline. With `--applied`, the driver reverses the patch for the baseline
and verifies byte-for-byte restoration after applying it again. All edits
happen in the disposable copy, which includes your other local changes on both
sides. Supply a nonempty repository-root Git diff that edits existing `.ex`
files under `app/apps/goodbase/lib` or `app/apps/goodbase_web/lib`. Because the
driver compiles and runs the supplied code locally, use trusted patches only
and keep the driver, fixtures, and policy outside the patch.

The default workload is `account.zone.save`. The default policy requires both
median times to improve by at least 20%. Pass `--policy FILE` to test another
claim. The bundled patch and policy give a runnable example.

```bash
"$driver/browser.sh" replay --workload notifications.batch --applied \
  --patch "$driver/batch.patch" --policy "$driver/batch.policy.json" "$work/inbox"
```

Read `result.json` even on nonzero exit. It links both run and build IDs,
summarizes policy checks, and lists missing evidence. A pass, exit 0, requires
distinct builds, trace-free trials, verified callback and query locations,
matching observations, and successful UI and persistence checks. A failed
policy or outcome returns exit 1. An otherwise passing comparison with missing
attribution returns inconclusive, exit 3, including when a query list is
truncated or Runtime reaches its source limit. Inspect `compare.json` for the
underlying verifier decision and `before/` and `after/` for diagnoses and
frozen runs. The driver keeps `fix.patch` and `policy.json`. An invalid patch
or failed build can stop the driver before a verdict exists.

### Prove a batching fix locally

Run the controlled N+1 regression with Git installed. It uses real database
work with tracing off and no artificial delay.

```bash
driver=app/apps/goodbase_runtime/test/acceptance
work=$(mktemp -d)
"$driver/browser.sh" regression "$work/batch"
jq . "$work/batch/result.json"
jq '.report.findings[] | select(.code == "db.repeat")' "$work/batch/before/diagnosis-1.json"
```

The shipped handler already batches writes. In the temporary copy only, the
driver copies `batch.patch` to `fix.patch` and reverses it to select IDs and
then fetch and update each row individually. It captures the baseline,
reapplies the patch, checks the file byte for byte against the original, and
recompiles before replaying. The baseline line numbers refer to that temporary
version. A regular `capture --workload notifications.batch` runs the checkout
as supplied.

Read `result.json` for the overall verdict. Each measured baseline must
attribute 12 repeated reads to the same lookup in `Notifications.mark_read/2`,
and each candidate must locate the single scoped update. The verifier applies
`policy.json` to the frozen runs, requiring 24 fewer queries, no repeat groups,
and at least a 20% reduction in both median callback time and median database
time. See `compare.json` for values, references, and coverage gaps. The
negative control in `missing.json` must report trial two as missing and return
inconclusive. Missing attribution also makes an otherwise passing result
inconclusive, exit 3. These timings describe the controlled fixture only.

### Investigate a checkout change

For a smoke test, run both sides of a known slowdown. The baseline adds 150 ms
to a database trigger, and the candidate removes that delay. This smoke test
checks the investigation workflow and makes no performance claim about
application code.

```bash
driver=app/apps/goodbase_runtime/test/acceptance
work=$(mktemp -d)
"$driver/save-loop.sh" "$work/demo" notifications.mark_all_read
jq '.data | {status, gate, checks, gaps}' "$work/demo/after/compare.json"
```

For an actual change, capture once, inspect the slow callback, and edit the
checkout before replaying. Leave `GB_DELAY` unset on both sides. Keep the
driver, database profile, fixtures, and policy fixed.

```bash
driver=app/apps/goodbase_runtime/test/acceptance
work=$(mktemp -d)
workload=account.zone.save
"$driver/browser.sh" capture --workload "$workload" "$work/before"
jq '.report | {coverage, findings, callback: (.focus |
  {module, event, duration_us, source, db, queries, omitted_queries})}' "$work/before/diagnosis-1.json"
jq '.samples[] | {outcome, metrics, gaps}' "$work/before/run.json"

# Follow focus.source to the save clause and inspect Accounts.update_account_settings/2.
# Make the change in this checkout, then run the candidate.
"$driver/browser.sh" capture --workload "$workload" "$work/after" "$work/before/run.json"
jq '.data | {status, gate, checks, gaps}' "$work/after/compare.json"
```

All plans use a fresh user and account per action, one warmup written to
`diagnosis-0.json`, and three sequential trials. The browser prepares the page,
arms a fresh tab for the selected view and event, performs one action, checks
the UI, and stops and seals the observation. The driver checks persisted state
through the Repo in the shared sandbox. Only a matching database value and UI
confirmation earn `ok`. A missing confirmation on a measured trial stays
unknown unless the database check fails. The verifier excludes warmups from the
verdict. A driver error stops capture, so never interpret partial files as a
pass.

Match each diagnosis to `run.json` by observation ID, revision, and root event.
Inspect query and queue sample counts before interpreting sums. Check that each
report's `build_id` matches its run, because investigation requires a build ID
for attribution. Keep the checkout revision and local diff with the evidence.
`fixture.json` records the delay and separate UI and database checks,
`manifest.json` records combined measured outcomes, and `freeze.json` holds the
CLI receipt. Freeze completes while the recorder is live. A successful freeze
alone says nothing about improvement.

The [example policy](../../app/apps/goodbase_runtime/test/acceptance/save-compare.policy.json)
requires at least a 20% reduction in both median handler time and median total
DB time. To change the checks, add `--policy FILE` before the output directory
on the candidate command. Comparing different workloads produces
`not_comparable` and exit 3. The comparison propagates the verifier exit code,
so read the JSON file even on nonzero exit. Missing required evidence, or
active or unknown tracing, can make timing checks inconclusive. Run traced
investigations separately.

### Register another action

Keep registration in the trusted checkout under
`app/apps/goodbase_runtime/test/acceptance/`.

1. Add a unique plan to `workloads.json` with its exact connected LiveView
   module and event. Set `unit` to the unit whose page it drives, and declare
   that unit first if it has none. A test fails when the unit is unknown or none
   of its `routes` opens that LiveView. Version the plan when the fixture, action, or checks
   change. The driver passes approved labels to the disposable recorder only.
2. Register the fixture ID with `fixture/1` in `workload_adapters_helper.exs`.
   Return a setup function taking the smoke-test delay flag and a zero-argument
   seed function. Seed returns `{browser_data_with_user, private_context}` for
   a fresh trial. Keep database handles and oracle inputs private.
3. Register the oracle ID with `oracle/1` in the same file. Return a function
   that reads persisted state using the private context and returns `true`,
   `false`, or `:unknown`. Check unaffected rows when scope matters.
4. Register the action ID in `actions.cjs`. Provide `prepare` before arming,
   `execute` for one interaction and its visible confirmation, and an `mfa` for
   separate tracing. Reuse existing adapters by ID where appropriate.
5. Run `node --test "$driver"/*_test.cjs` and the Runtime Mix tests, then run
   `goodbase runtime investigate --workload ID --out NEW_DIR --json`. Verify
   the root, coverage, and both outcomes before choosing a policy.

## Find the right VM

Build the [CLI](../../clients/cli/README.md) with its default Cargo features on
Linux. With the optional `goodbase_runtime` app selected, start Phoenix from
the umbrella root. Set `GOODBASE_RUNTIME=1` in the launching shell, because
Runtime reads it before dotenv.

```sh
cd app
GOODBASE_RUNTIME=1 mix phx.server
```

In another shell in the same checkout, run the following commands. The example
selects an instance only when exactly one VM is running. If several VMs appear,
pick the intended `runtime_id` from discovery and assign it to `VM`.

```sh
goodbase runtime discover --json | jq '.data.instances'
VM=$(goodbase runtime discover --json | jq -er '.data.instances | select(length == 1) | .[0].runtime_id')
goodbase runtime overview --instance "$VM" --json
goodbase runtime processes --sort queue --limit 10 --instance "$VM"
goodbase runtime observe status --instance "$VM"
```

The Unix socket restricts access to the same OS user. Use a trusted development
account. Local discovery needs no API credentials. After a VM restart,
rediscover and discard old process handles and observation IDs. Check the
capabilities in `overview` before using an optional operation.

## Isolate a settings save

Open an account's settings page as an admin. In that tab's console, generate a
one-use tag and copy the returned string into the shell variable `TAG`.

```js
const bytes = crypto.getRandomValues(new Uint8Array(16))
const tag = btoa(String.fromCharCode(...bytes))
  .replaceAll("+", "-").replaceAll("/", "_").replaceAll("=", "")
sessionStorage.setItem("gb.runtime.tab", tag)
tag
```

Reload the tab and wait for the LiveView to connect. The browser consumes the
tag on the first main join. After a reconnect, generate a fresh tag and reload
again. Keep the tag out of logs and URLs.

```sh
KEY=$(cat /proc/sys/kernel/random/uuid)
OBS=$(goodbase runtime observe start --instance "$VM" --tab "$TAG" \
  --view GoodBaseWeb.AccountSettingsLive --event save --key "$KEY" --json \
  | jq -er 'select(.ok and .data.match == "armed") | .data.observation_id')
```

Wait for a valid observation ID before saving. Retry an uncertain start with
the same key and arguments. Change the time zone and save once. Independently
check the confirmation and persisted selection, because a handler can finish
fast even when validation rejects the change.

```sh
goodbase runtime observe stop "$OBS" --instance "$VM" --json
goodbase runtime observe get "$OBS" --instance "$VM" --json
goodbase runtime observe events "$OBS" --instance "$VM" --limit 50 --json
```

While `.data.state` is `draining`, repeat `get` until it is `sealed`. Expect
`.data.match` to be `claimed`. Check the revision and coverage on each page.
Pass `.data.next_cursor` back with `--cursor` until it is `null`, keeping the
same filters and limit. A gap can mean the recorder lost an event, so treat
missing counts as unknown. The in-memory recorder enforces age, byte, and event
limits, so read observations soon after sealing. Use `observe start --window`
for VM-wide activity when attribution to one action is not needed.

## Explain the selected save

Use the sealed observation's revision to keep the list and detail on the same
snapshot. In Bash, select the single matching callback and inspect its
evidence.

```bash
REV=$(goodbase runtime observe get "$OBS" --instance "$VM" --json \
  | jq -er 'select(.ok and .data.state == "sealed") | .data.revision')
scope=(--instance "$VM" --observation "$OBS" --snapshot "$REV")
EVENT=$(goodbase runtime diagnose "${scope[@]}" --json | jq -er '
  [.data.invocations[] | select(.event == "save" and .module == "GoodBaseWeb.AccountSettingsLive")]
  | select(length == 1) | .[0].event_id')
goodbase runtime diagnose "${scope[@]}" --focus "$EVENT"
goodbase runtime diagnose "${scope[@]}" --focus "$EVENT" --json \
  | jq -e 'select(.ok) | .data | {coverage, db: .focus.db, findings, metrics}'
```

Check `queue_us` for time waiting to check out a database connection and
`query_us` for time executing queries. Each timing includes its sample count,
population, and missing count. The sums can overlap with handler time. Inspect
`db.repeat` for groups of repeated `SELECT` queries within the callback. A
`null` value means the recorder lacked enough evidence. A group is a lead to
investigate, and its fingerprint is scoped to this observation.

### Locate a slow query

The focused diagnosis lists synchronous database completions in
`focus.queries`, slowest execution first. The list includes transaction
controls. A `null` measurement sorts last, and a missing measurement is
unknown. Check `focus.omitted_queries` before assuming the list is exhaustive.
Use `--limit 50` to request more detail within the response budget.

```bash
goodbase runtime diagnose "${scope[@]}" --focus "$EVENT" --limit 50 --json |
  jq -e 'select(.ok) | .data.focus |
    {omitted_queries, queries: [.queries[] |
      {event_id, operation, result, query_us, queue_us, source, source_gap}]}'
```

Join a query to ordinary observation events by `event_id`. The slowest measured
row corresponds to `focus.db.query_us.max_event_id`. Follow `source.path` and
`source.line` to the nearest verified application call in the Repo stack. In
the delayed account demo, this leads to `Repo.update()` inside
`GoodBase.Accounts.update_account_settings/2`. For repeated `SELECT` queries,
inspect `owners[].groups[].sites` and `missing_sites` for call counts by
location. A call site locates the application request, though database
triggers, locks, and other work can contribute to its cost.

The recorder inspects up to 24 supplied stack frames. Each diagnosis considers
the first 64 distinct location hints, starting with the focused callback and
then synchronous queries in descending query time. It rechecks up to eight
distinct modules, reading each artifact once per report. Failed reads count
toward that budget. Each line must match its own captured code identity,
fingerprint, and source annotations. A later report rechecks the files, even
for the same observation.

Runtime exports no SQL, bind parameters, or stack frames. A missing stack or
unverified frame can produce `source_unavailable`, a changed artifact produces
`source_stale`, and either budget can produce `source_limit`. These gaps affect
navigation while measured query cost stays available. An otherwise passing
patch replay stays inconclusive if a required query lacks a verified location.
Inspect `result.json` under `source_gaps` for the file and event ID.

The disposable driver enables Ecto stacktraces on both sides and labels the
profile `sandbox.stack.v1`. Recapture older baselines before comparing against
this profile.

## Verify the running build

Development enables automatic source hints for LiveViews under
`goodbase_web/lib/goodbase_web/live/` and modules directly calling
`GoodBase.Repo` in the selected, trusted `:goodbase` and `:goodbase_web` apps.
No handwritten manifest is needed. The
[manifest compiler](../../app/apps/goodbase_runtime/lib/goodbase/runtime/build_manifest.ex)
uses Mix's compiler records to check source bytes and compiled paths, and it
embeds private SHA-256 digests for local builds. The build ID fingerprints the
compiled Elixir library modules of `:goodbase` and `:goodbase_web`. It can
differ across build directories and excludes optional apps, external
dependencies, database state, and runtime configuration.

```bash
goodbase runtime overview --instance "$VM" --json |
  jq -e 'select(.ok) | {build: .data.build_id, gaps: .coverage.gaps}'
goodbase runtime diagnose "${scope[@]}" --focus "$EVENT" --json |
  jq -e 'select(.ok) | .data | {build_id, revision, source: .focus.source,
    reason: .focus.source_gap, gaps: .coverage.gaps}'
```

The [source index](../../app/apps/goodbase_runtime/lib/goodbase/runtime/source_index.ex)
rechecks loaded code, the BEAM file, and the workspace file before returning a
location. Editing a file can leave an old observation's build ID intact while
its location becomes `source_stale`. Keep the timings and discard the path.
Freeze before rebuilding. Restart Phoenix, rediscover the VM, and capture a new
save after a change, because a hot reload does not refresh the recorder's
capture inventory.

Missing or unsupported Mix evidence disables automatic attribution. An explicit
`:manifest` under `:goodbase_runtime, GoodBase.Runtime.Diagnostics` takes
precedence and has no automatic build ID. Set `trusted_apps: []` there to
disable source attribution. Production builds embed no records.

Run `app/apps/goodbase_runtime/test/acceptance/browser.sh` without arguments to
check the edit cycle. It shifts the save clause in a disposable copy, checks
that the old report withholds its location, recompiles, and checks the new
fingerprint and line number.

## Check whether a function ran

For any registered workload on OTP 27 or 28, run a separate traced action. The
driver checks the database outcome, stops the trace, waits for a sealed
observation, and verifies the overlap against the focused callback. It writes
`trace.json` only after those checks pass and never freezes a traced action as
a timing trial.

```bash
driver=app/apps/goodbase_runtime/test/acceptance
work=$(mktemp -d)
"$driver/browser.sh" trace --workload account.zone.save "$work/save"
"$driver/browser.sh" trace --workload notifications.mark_all_read "$work/inbox"
jq '{outcome, callback: .report.focus.span_id, source: .report.focus.source,
     calls: .trace.events, gaps: .trace.gaps}' "$work/save/trace.json"
```

Tracing is off by default. On a supported OTP 27 or 28 development VM, opt in
through `app/config/user_app.exs` and restart with `GOODBASE_RUNTIME=1`.

```elixir
import Config

if config_env() == :dev do
  config :goodbase_runtime, GoodBase.Runtime.Tracing,
    enabled: true,
    applications: [:goodbase, :goodbase_web]
end
```

Check for `trace.v1` in `overview`, then arm a fresh settings observation as
above. Before pressing Save, run the following in Bash. The target is the view
ID from the open observation, and the selector is a module, function, and
arity.

```bash
VIEW=$(goodbase runtime observe get "$OBS" --instance "$VM" --json | jq -er '.data.selector.view_id')
scope=(--instance "$VM" --observation "$OBS" --view "$VIEW" --mfa GoodBase.Accounts.update_account_settings/2 --duration-ms 15000)
goodbase runtime trace plan "${scope[@]}"
TRACE=$(goodbase runtime trace start "${scope[@]}" --json | jq -er '.data.trace_id')
```

Save within 15 seconds. Stop the trace, stop the observation, and wait for
`observe get` to report `sealed` before reading the trace again.

```bash
goodbase runtime trace stop "$TRACE" --instance "$VM" --json
goodbase runtime observe stop "$OBS" --instance "$VM" --json
goodbase runtime observe get "$OBS" --instance "$VM" --json
# Once sealed, match overlap_span_id to the focused diagnosis's span_id.
goodbase runtime trace read "$TRACE" --instance "$VM" --json |
  jq -e 'select(.ok) | .data | {coverage, cleanup, events, gaps, next_cursor}'
```

A non-null `overlap_span_id` means the call occurred strictly inside the single
recorded callback on the targeted LiveView process. Match within the same VM,
recorder epoch, and observation. The call keeps its own event ID and
`evidence: "unlinked"`. Overlap cannot establish causality, the return value,
or whether a write committed.

A `null` hint with `correlation_unavailable` leaves attribution unknown. This
includes process-only traces, windows, open or incomplete observations,
ambiguous callbacks, ties at microsecond boundaries, and reads exceeding the
1,000-sequence scan budget. Check trace coverage and cleanup separately. The
writer reserves 1 KiB per entry with at most 256 entries per trace. Trace
points stay out of ordinary observation pages. Repeat the action in a fresh
observation with tracing off before comparing timings.

## Freeze a run before restarting

From `app/`, have the test driver write a
[manifest](../../app/apps/goodbase_runtime/test/fixtures/facts/save.manifest.json)
with the actual workload labels, warmups, and one to ten sequential trials.
Give each trial a distinct sealed observation ID from the same recorder
generation. Use `ok` only after independent functional checks pass, `failed`
for a rejected save, and `unknown` for an unchecked outcome. A missing trial
can use a `null` ID with `unknown`, and at least one observation must exist.

```sh
goodbase runtime verify freeze --instance "$VM" --manifest before.json --out before.run.json --json
```

The CLI creates a new mode-0600 file and refuses to replace an existing file.
After the change, rediscover the VM, repeat the same workload, and freeze the
new observations to `after.run.json`. Keep the driver, fixture, oracle, and
database profile consistent. Use a timing policy only for trace-free trials.

## Evaluate saved runs offline

From `app/` in a trusted checkout, compile the Mix helper once with
`mix compile`. These examples use
[shared verification fixtures](../../app/apps/goodbase_runtime/test/fixtures/facts)
and work with the server stopped.

```sh
facts=apps/goodbase_runtime/test/fixtures/facts
goodbase runtime verify assert --run "$facts/save.run.json" \
  --policy "$facts/save.policy.json" --json
goodbase runtime verify compare --baseline "$facts/save.run.json" \
  --candidate "$facts/candidate.run.json" --policy "$facts/compare.policy.json" --json
```

The assertion passes. The single-trial comparison is inconclusive and
recommends two additional trials per side. The CLI applies a conservative
consistency check to timing comparisons on the existing frozen values. Inspect
each timing check's `confidence.rationale` and `additional_trials`. Relative
improvements require at least three trials per side, and every
baseline-candidate pair must agree with the reduced verdict. For absolute
medians, each candidate trial must agree. Mixed results recommend two more
trials. Absolute maximum budgets and count checks keep their direct verdicts.
A consistent regression or a failed candidate outcome still fails.

This heuristic gives no statistical confidence interval. For noisy timings,
rerun both sides with the same enlarged trial plan, using odd counts from 3 to
9 for medians and up to 10 for maximums. At the cap, investigate variability
separately. Never append to a frozen file or discard inconvenient samples.
Restore missing evidence before collecting more trials.

For automation, exit 0 means pass, 1 means failed checks, 2 means invalid
input, 3 means inconclusive evidence, and 4 means an operational error. A
completed evaluation can return `.ok == true` with a failing verdict. Inspect
`.data.status`, `.data.gate`, and `.data.gaps` before drawing a conclusion.
