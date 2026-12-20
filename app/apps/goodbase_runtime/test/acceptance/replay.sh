# Sourced by browser.sh inside its disposable application copy.
run_replay() {
  [[ $tmp == /tmp/gb-browser.* && $PWD == "$tmp/app" ]] || return 1
  mkdir "$out/before" "$out/after"
  cp -- "$patch_file" "$out/fix.patch"
  cp -- "$policy" "$out/policy.json"
  local apply=("${local_env[@]}" git -C "$tmp" apply)
  local patch="$out/fix.patch" stats summary file added removed
  stats=$("${apply[@]}" --numstat "$patch") || return 2
  summary=$("${apply[@]}" --summary "$patch") || return 2
  # Only edit existing application sources. Keep fixtures and the verifier fixed.
  [[ -n $stats && -z $summary ]] || return 2
  while IFS=$'\t' read -r added removed file; do
    if [[ ! $added =~ ^[0-9]+$ || ! $removed =~ ^[0-9]+$ ||
          ! $file =~ ^app/apps/(goodbase|goodbase_web)/lib/.+\.ex$ ||
          ! -f $tmp/$file || $(realpath -e "$tmp/$file") != "$tmp/$file" ]]; then
      echo "Expected edits to existing GoodBase or GoodBaseWeb Elixir sources: $file" >&2
      return 2
    fi
    (cd "$tmp" && sha256sum -- "$file") >> "$tmp/original.sha256"
  done <<< "$stats"

  local lines=()
  if (( applied )); then
    "${apply[@]}" --reverse "$patch" || return 2
  else
    "${apply[@]}" --check "$patch" || return 2
  fi
  if [[ $mode == regression ]]; then
    lines+=("$(grep -nF 'notification = Repo.get!(query, id)' apps/goodbase/lib/goodbase/notifications.ex | cut -d: -f1)")
  fi
  "${local_env[@]}" GB_MODE=capture GB_DELAY=0 GB_CAPTURE="$out/before" mix run --no-start "$acceptance/browser_helper.exs" || exit 4

  "${apply[@]}" "$patch"
  if (( applied )); then (cd "$tmp" && sha256sum --check original.sha256); fi
  "${local_env[@]}" GB_DELAY=0 GB_CAPTURE="$out/after" mix run --no-start "$acceptance/browser_helper.exs" || exit 4

  local compare=("${local_env[@]}" "$tmp/goodbase" runtime verify compare
    --baseline "$out/before/run.json" --policy "$out/policy.json" --json)
  if [[ $mode == regression ]]; then
    lines+=("$(grep -nF '{count, _} = Repo.update_all(query, set: [read_at: DateTime.utc_now()])' apps/goodbase/lib/goodbase/notifications.ex | cut -d: -f1)")
    local negative=0
    "${compare[@]}" --candidate "$out/after/missing/run.json" > "$out/missing.json" || negative=$?
    [[ $negative == 3 ]] || return 1
  fi
  local verdict=0
  "${compare[@]}" --candidate "$out/after/run.json" > "$out/compare.json" || verdict=$?
  case $verdict in 0|1|3) ;; *) return "$verdict" ;; esac
  node "$acceptance/replay.cjs" "$out" "$workload" "$verdict" "${lines[@]}" | tee "$out/result.json"
}
