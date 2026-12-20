# Shared by launch, doctor and cleanup. Source it; do not run it.
set -euo pipefail

SCRIPTS="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(git -C "$SCRIPTS" rev-parse --show-toplevel)"
APP_DIR="$REPO_ROOT/app"
VERIFY_ROOT="$REPO_ROOT/.verify/goodbase"
DB_PREFIX="goodbase_verify_"
PG_URL_BASE="ecto://postgres:postgres@localhost"

# Loads the instance this shell should act on: $VERIFY_RUN_DIR when set,
# otherwise the instance the last launch recorded in .verify/goodbase/current.
load_instance() {
  local dir="${VERIFY_RUN_DIR:-}"
  if [ -z "$dir" ] && [ -f "$VERIFY_ROOT/current" ]; then dir="$(cat "$VERIFY_ROOT/current")"; fi
  if [ -z "$dir" ] || [ ! -f "$dir/instance.env" ]; then
    echo "no instance: run scripts/launch first (or set VERIFY_RUN_DIR)" >&2
    return 1
  fi
  # shellcheck disable=SC1091
  . "$dir/instance.env"
}

free_port() {
  python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])'
}

alive() { [ -n "${1:-}" ] && kill -0 "$1" 2>/dev/null; }
