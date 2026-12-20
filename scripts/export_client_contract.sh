#!/usr/bin/env bash
# Export the downstream product client contract bundle (openapi.app.json,
# optional search.gen.ts, and manifest.json with SHA-256 digests) atomically.
# Usage: scripts/export_client_contract.sh <output-dir> [ApiSpecModule]
set -euo pipefail

if [[ $# -lt 1 ]]; then
  echo "Usage: $0 <output-dir> [ApiSpecModule]" >&2
  exit 1
fi

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"
OUT_DIR="$1"
SPEC_MODULE="${2:-GoodBaseWeb.ApiSpec}"

case "$OUT_DIR" in
  /*) ABS_OUT="$OUT_DIR" ;;
  *) ABS_OUT="$(pwd -P)/$OUT_DIR" ;;
esac

PARENT_DIR="$(dirname "$ABS_OUT")"
mkdir -p "$PARENT_DIR"
STAGE_DIR="$(mktemp -d "$PARENT_DIR/.goodbase-contract-stage.XXXXXX")"
trap 'rm -rf "$STAGE_DIR"' EXIT

(
  cd "$REPO_ROOT/app"
  PORT=4000 PHX_HOST=localhost mix goodbase.openapi.export --scope app --spec "$SPEC_MODULE" "$STAGE_DIR/openapi.app.json"
  SEARCH_ACTIVE="$(elixir -r umbrella_apps.exs -e 'IO.write(:goodbase_search in GoodBase.UmbrellaApps.active_apps("."))')"
  if [[ "$SEARCH_ACTIVE" == "true" ]]; then
    mix goodbase.search.gen.types "$STAGE_DIR/search.gen.ts"
    if command -v bun >/dev/null 2>&1 && [[ -f "$REPO_ROOT/node_modules/.bin/biome" ]]; then
      (cd "$REPO_ROOT" && bunx biome format --write "$STAGE_DIR/search.gen.ts" >/dev/null 2>&1 || true)
    fi
  fi
)

python3 - "$REPO_ROOT" "$STAGE_DIR" <<'PY'
import hashlib, json, os, re, subprocess, sys

repo_root, stage_dir = sys.argv[1], sys.argv[2]

def sha256_file(path: str) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(65536), b""):
            h.update(chunk)
    return h.hexdigest()

try:
    backend_rev = subprocess.check_output(
        ["git", "-C", repo_root, "rev-parse", "HEAD"], text=True, stderr=subprocess.DEVNULL
    ).strip()
except Exception:
    backend_rev = "unknown"

ts_pkg = json.load(open(os.path.join(repo_root, "packages", "api-client", "package.json")))
ts_version = ts_pkg["version"]

cargo_toml = open(os.path.join(repo_root, "crates", "goodbase-client", "Cargo.toml")).read()
m = re.search(r'^version\s*=\s*"([^"]+)"', cargo_toml, re.MULTILINE)
rust_version = m.group(1) if m else ts_version

swift_version_path = os.path.join(repo_root, "sdks", "swift", "VERSION")
swift_version = (
    open(swift_version_path).read().strip()
    if os.path.isfile(swift_version_path)
    else ts_version
)

openapi_path = os.path.join(stage_dir, "openapi.app.json")
search_path = os.path.join(stage_dir, "search.gen.ts")
search_enabled = os.path.isfile(search_path)

sha_map = {"openapi.app.json": sha256_file(openapi_path)}
if search_enabled:
    sha_map["search.gen.ts"] = sha256_file(search_path)

manifest = {
    "formatVersion": 1,
    "backendRevision": backend_rev,
    "sdkVersions": {
        "typescript": ts_version,
        "swift": swift_version,
        "rust": rust_version,
    },
    "generatorVersion": "1",
    "searchEnabled": search_enabled,
    "sha256": sha_map,
}

with open(os.path.join(stage_dir, "manifest.json"), "w", encoding="utf-8") as f:
    json.dump(manifest, f, indent=2)
    f.write("\n")
PY

# Atomic swap: replace output only after every step succeeded
rm -rf "$ABS_OUT"
mv "$STAGE_DIR" "$ABS_OUT"
trap - EXIT
