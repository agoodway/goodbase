#!/usr/bin/env bash
set -euo pipefail
umask 077
dir=${1:?usage: save-loop.sh NEW_DIR [WORKLOAD]}
workload=${2:-account.zone.save}
if [[ $workload == notifications.batch ]]; then exec "$(dirname "$0")/browser.sh" regression "$dir"; fi
mkdir -- "$dir"
driver="$(dirname "$0")/browser.sh"
GB_DELAY=1 "$driver" capture --workload "$workload" "$dir/before"
GB_DELAY=0 "$driver" capture --workload "$workload" "$dir/after" "$dir/before/run.json"

for side in before after; do
  jq -se --arg id "$workload" --arg side "$side" '
    .[0] as $run | .[1:] as $actions |
    $run.workload.id == $id and
    $run.environment.capture.trace == "off" and
    ($run.samples | length) == 3 and
    ($actions | length) == 4 and
    ([$actions[].observation_id] | unique | length) == 4 and
    all(range(0;3); . as $i |
      $run.samples[$i] as $trial | $actions[$i+1] as $action |
      ($run.build_id | test("^build_[0-9a-f]{32}$")) and
      $run.build_id == $action.report.build_id and
      $trial.outcome == "ok" and $action.confirmation == "ok" and
      $trial.observation_id == $action.observation_id and
      $trial.revision == $action.report.revision and
      $trial.root_event_id == $action.report.focus.event_id and
      $action.report.focus.event == $run.workload.root.event and
      $action.report.focus.module == $run.workload.root.view and
      $action.report.focus.source.kind == "definition" and
      ($action.report.focus as $focus |
        $focus.db.query_us.samples > 0 and
        ($focus.queries | length) + $focus.omitted_queries == $focus.db.completions and
        $focus.queries[0].query_us == $focus.db.query_us.max and
        ($side != "before" or (
          $focus.queries[0].event_id == $focus.db.query_us.max_event_id and
          $focus.queries[0].operation == "UPDATE" and
          $focus.queries[0].query_us >= 150000 and
          $focus.queries[0].source.kind == "callsite" and
          $focus.queries[0].source.path == (if $id == "account.zone.save"
            then "app/apps/goodbase/lib/goodbase/accounts.ex"
            else "app/apps/goodbase/lib/goodbase/notifications.ex" end)
        ))))
  ' "$dir/$side/run.json" "$dir/$side"/diagnosis-*.json >/dev/null
done
jq -e '.ok and .data.status == "pass" and (.data.checks | length) == 2' "$dir/after/compare.json" >/dev/null
