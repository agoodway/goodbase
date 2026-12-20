#!/usr/bin/env bash
# Export one registered plugin's versioned OpenAPI contract bundle atomically.
# Usage: scripts/export_plugin_contract.sh <plugin-id> <output-dir> [ApiSpecModule]
set -euo pipefail

if [[ $# -lt 2 ]]; then
  echo "Usage: $0 <plugin-id> <output-dir> [ApiSpecModule]" >&2
  exit 1
fi

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"
PLUGIN_ID="$1"
OUT_DIR="$2"
SPEC_MODULE="${3:-GoodBaseWeb.ApiSpec}"

case "$OUT_DIR" in
  /*) ABS_OUT="$OUT_DIR" ;;
  *) ABS_OUT="$(pwd -P)/$OUT_DIR" ;;
esac

PARENT_DIR="$(dirname "$ABS_OUT")"
mkdir -p "$PARENT_DIR"
STAGE_DIR="$(mktemp -d "$PARENT_DIR/.goodbase-plugin-contract.XXXXXX")"
trap 'rm -rf "$STAGE_DIR"' EXIT

(
  cd "$REPO_ROOT/app"
  PORT=4000 PHX_HOST=localhost mix goodbase.openapi.export \
    --scope plugin --plugin "$PLUGIN_ID" --spec "$SPEC_MODULE" \
    "$STAGE_DIR/openapi.json"
)

PLUGIN_VERSION="${GOODBASE_PLUGIN_VERSION:-0.1.0-alpha.1}"

python3 - "$PLUGIN_ID" "$PLUGIN_VERSION" "$STAGE_DIR" <<'PY'
import hashlib, json, os, sys

plugin_id, version, stage_dir = sys.argv[1], sys.argv[2], sys.argv[3]
openapi_path = os.path.join(stage_dir, "openapi.json")

doc = json.load(open(openapi_path, encoding="utf-8"))
if not isinstance(doc, dict) or not doc.get("paths"):
    print(
        f"Error: plugin '{plugin_id}' is unknown or exposes no OpenAPI operations.",
        file=sys.stderr,
    )
    sys.exit(1)

h = hashlib.sha256()
with open(openapi_path, "rb") as f:
    for chunk in iter(lambda: f.read(65536), b""):
        h.update(chunk)

manifest = {
    "formatVersion": 1,
    "kind": "plugin-contract",
    "id": plugin_id,
    "version": version,
    "digest": h.hexdigest(),
    "openapi": "openapi.json",
}

with open(os.path.join(stage_dir, "manifest.json"), "w", encoding="utf-8") as f:
    json.dump(manifest, f, indent=2)
    f.write("\n")
PY

rm -rf "$ABS_OUT"
mv "$STAGE_DIR" "$ABS_OUT"
trap - EXIT
