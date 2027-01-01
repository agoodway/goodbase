---
name: gb-runtime-investigate
description: Reproduce a registered GoodBase browser workload, rank callback and query costs, investigate N+1 reads, replay a trusted candidate patch or evaluate frozen runs with goodbase runtime verify. Use gb-runtime for an existing live VM or a one-off tab.
---

# GoodBase Runtime Investigate

Use a trusted Linux checkout. The driver executes application and patch code in a disposable copy with local PostgreSQL, Phoenix and Chromium. No running VM is required. Check [driver prerequisites](../../../docs/runtime/README.md#replay-a-liveview-workload-locally) and work from the repository root. Keep artifacts private.

## Choose the workload and claim

```bash
cargo build --locked --manifest-path clients/cli/Cargo.toml
gb=clients/cli/target/debug/goodbase
driver=app/apps/goodbase_runtime/test/acceptance
"$driver/browser.sh" list | jq '.[] | {id, unit, root, fixture, action, oracle, trials}'
work=$(mktemp -d)
```

Starting from a slow unit, pick a workload with that `unit`. Match the actual action and independent database check. For an unregistered flow use [gb-runtime](../gb-runtime/SKILL.md) on a live tab, or [register adapters](../../../docs/runtime/README.md#register-another-action) if extending coverage is in scope. Never substitute a different workload silently.

## Reproduce and diagnose

```bash
id=account.zone.save
rc=0
"$gb" runtime investigate --workload "$id" --out "$work/run" --json > "$work/result.json" || rc=$?
echo "exit $rc"
jq '{ok, error, data: (.data | {status, before, outcomes, diagnosis, gaps, source_gaps})}' "$work/result.json"
```

Use a new output directory for every run. A capture pass establishes reproduction and attribution. Check both browser and database booleans for every measured observation. For account saves, the browser checks the flash and selected zone, and Ecto reloads the UTC fixture to confirm Chicago.

Read `.data.diagnosis.before` for the highest callback durations, query times and repeated read groups. Check omissions. Follow observation, event and finding IDs into `diagnosis-N.json` where N is warmups plus trial minus one. Cite verified source lines against the matching build. Do not sum overlapping costs or assume repeated reads are redundant.

## Verify a candidate

Choose a policy that tests the claim before interpreting results. The default requires 20% improvement in both median handler and database time. Use count checks for a query-count claim. The following controlled example adds 16 redundant reads to the disposable baseline by reversing a bundled patch. It demonstrates the workflow without changing the checkout.

```bash
rc=0
"$gb" runtime investigate --workload account.zone.save --out "$work/fix" \
  --patch "$driver/account.patch" --applied --policy "$driver/account.policy.json" \
  --json > "$work/fix.json" || rc=$?
echo "exit $rc"
jq '{ok, error, data: (.data | {status, before, after, outcomes, checks, gaps, source_gaps, comparison_gaps})}' "$work/fix.json"
```

For a real fix, replace the example workload, patch and policy together. Use `--applied` only if the checkout already contains the change. Otherwise the checkout is the baseline. Isolate the intended edits in a repository-root diff of existing GoodBase or GoodBaseWeb Elixir library files. Preserve unrelated local edits. Never apply or reverse the patch in the working tree to run this comparison.

## Decide what the evidence supports

- Check process exit, `.ok` and `.data.status`. Exit 0 passes, 1 fails, 2 indicates invalid input, 3 is inconclusive and 4 indicates an operational error. A completed failing evaluation can have `.ok == true`.
- Require distinct builds, matching workloads, trace-free trials and both outcomes. Compare ranked evidence on both sides. Keep explicit regressions visible even when other checks lack evidence.
- For noisy timings inspect each check’s `confidence.rationale` and `additional_trials`. Rerun both sides with the same enlarged plan within [trial limits](../../../docs/runtime/README.md#evaluate-saved-runs-offline). Repair evidence gaps first. Keep tracing separate.
- To evaluate saved evidence offline, use `"$gb" runtime verify compare --baseline "$work/fix/before/run.json" --candidate "$work/fix/after/run.json" --policy "$work/fix/policy.json" --json`. This evaluates the policy only. Retain the investigation’s source and outcome checks.
- Report the verdict, measured change, independent outcome, verified locations, artifact paths and limitations. Label controlled fixtures explicitly.
