#!/usr/bin/env bash
set -euo pipefail

changes=$(git status --porcelain --untracked-files=all -- packages/api-client/src/generated)
if [[ -n $changes ]]; then
  printf '%s\n' "$changes"
  exit 1
fi
