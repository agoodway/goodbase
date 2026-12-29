#!/usr/bin/env bash
# Copy a client template candidate outside the Goodbase checkout without Git
# metadata, build outputs, or preinstalled dependencies, reject escaping
# symlinks, and verify its standalone install/build/test commands using fresh
# package caches.
#
# Usage: scripts/test_client_template.sh <name> <candidate-directory>
#   <name>: astro | extension | web | ios | desktop | cli | fixture
set -euo pipefail

if [[ $# -ne 2 ]]; then
  echo "Usage: $0 <astro|extension|web|ios|desktop|cli|fixture> <candidate-dir>" >&2
  exit 2
fi

NAME="$1"
CANDIDATE="$(cd "$2" && pwd -P)"

case "$NAME" in
  astro|extension|web|ios|desktop|cli|fixture) ;;
  *)
    echo "Unsupported template name: $NAME" >&2
    exit 2
    ;;
esac

# Reject any symlink inside the candidate that resolves outside the candidate root
python3 - "$CANDIDATE" <<'PY'
import os, sys

root = os.path.realpath(sys.argv[1])
skip_dirs = {".git", "node_modules", "dist", "target", "_build", ".astro", ".wxt", ".output", ".build", ".swiftpm"}

for dirpath, dirnames, filenames in os.walk(root, followlinks=False):
    dirnames[:] = [d for d in dirnames if d not in skip_dirs]
    for entry in list(dirnames) + list(filenames):
        full = os.path.join(dirpath, entry)
        if os.path.islink(full):
            resolved = os.path.realpath(full)
            if resolved != root and not resolved.startswith(root + os.sep):
                print(f"ERROR: symlink escapes candidate root: {os.path.relpath(full, root)} -> {resolved}", file=sys.stderr)
                sys.exit(1)
PY

WORK_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/gb_client_template_${NAME}_XXXXXX")
SANDBOX="$WORK_ROOT/template"
CACHE_DIR="$WORK_ROOT/caches"
mkdir -p "$SANDBOX" "$CACHE_DIR/bun" "$CACHE_DIR/cargo"

cleanup() {
  rm -rf "$WORK_ROOT"
}
trap cleanup EXIT

# Copy tracked files if candidate is a git repo, otherwise copy directory excluding build/dep caches
if git -C "$CANDIDATE" rev-parse --is-inside-work-tree >/dev/null 2>&1 && \
   [[ "$(git -C "$CANDIDATE" rev-parse --show-toplevel)" == "$CANDIDATE" ]]; then
  git -C "$CANDIDATE" archive --format=tar HEAD | tar -xf - -C "$SANDBOX"
else
  # Filter with find: tar implementations disagree on whether excludes match nested paths.
  (cd "$CANDIDATE" && find . -mindepth 1 -maxdepth 1 \
    ! -name .git \
    ! -name node_modules \
    ! -name dist \
    ! -name target \
    ! -name _build \
    ! -name .astro \
    ! -name .wxt \
    ! -name .output \
    ! -name .build \
    ! -name .swiftpm \
    ! -name .env \
    ! -name .env.local \
    -print0 | tar -cf - --null -T -) | tar -xf - -C "$SANDBOX"
fi

# Ensure zero git metadata exists inside the isolated copy
rm -rf "$SANDBOX/.git"

export BUN_INSTALL_CACHE_DIR="$CACHE_DIR/bun"
export PLAYWRIGHT_BROWSERS_PATH="${PLAYWRIGHT_BROWSERS_PATH:-$HOME/.cache/ms-playwright}"
export XDG_CACHE_HOME="$CACHE_DIR/xdg"
mkdir -p "$XDG_CACHE_HOME"

cd "$SANDBOX"

case "$NAME" in
  fixture)
    if [[ ! -f package.json ]]; then
      echo "ERROR: fixture missing package.json" >&2
      exit 1
    fi
    bun install --no-cache
    bun test
    ;;
  astro)
    bun install --frozen-lockfile
    just check
    ;;
  extension)
    bun install --frozen-lockfile
    just check
    ;;
  web)
    bun install --frozen-lockfile
    just check
    ;;
  ios)
    if [[ -f package.json ]]; then
      bun install --frozen-lockfile
    fi
    just check-generated
    if [[ "$(uname -s)" == "Darwin" ]]; then
      just check
    fi
    ;;
  desktop|cli)
    export RUSTUP_HOME="${RUSTUP_HOME:-$HOME/.rustup}"
    export CARGO_HOME="$CACHE_DIR/cargo"
    CARGO_BUILD_JOBS="${CARGO_BUILD_JOBS:-2}" just check
    ;;
esac

echo "ISOLATED_TEMPLATE_CHECK_PASSED: $NAME"
