#!/usr/bin/env bash
# Run with bash. Outside Actions, put $HOME/.local/bin first on PATH in the calling shell.
set -euo pipefail

version=0.18.0
platform="$(uname -s)-$(uname -m)"
case "$platform" in
  Linux-aarch64|Linux-arm64)
    target=aarch64-unknown-linux-gnu
    digest=107b0770e8161e7a4b44008ae8967ba4d90424d45b78133837907428840fdb42 ;;
  Linux-x86_64)
    target=x86_64-unknown-linux-gnu
    digest=da1ba36f85c83aa620ef73c1b8399a3ac68511f0ef0dcdf529485dec708cba2a ;;
  Darwin-arm64|Darwin-aarch64)
    target=aarch64-apple-darwin
    digest=a7ff9b9bd0a0faf8bee2f65b53b8da5a52e2a99d7318dac972067f08f5efcb70 ;;
  Darwin-x86_64)
    target=x86_64-apple-darwin
    digest=2b82aa5878fc22d803180e287a78062bd704536d647542bc782d6fbe42fb75fe ;;
  *) echo "Unsupported GoodFlows platform: $platform" >&2; exit 1 ;;
esac

# Never restore an executable from cache. Verify a private copy even on warm runs.
if [[ ${GITHUB_ACTIONS:-} == true ]]; then
  case ${GITHUB_EVENT_NAME:-} in
    push) scope=actions-push ;;
    *) scope=actions-untrusted ;;
  esac
elif [[ -n ${CI:-} ]]; then
  scope=ci
elif [[ ${AMP_ORB:-} == 1 ]]; then
  scope=orb
else
  scope=local
fi
asset="goodflows-v$version-$target.tar.gz"
cache="${XDG_CACHE_HOME:-$HOME/.cache}/goodflows-bootstrap/$scope/$digest"
bin="$HOME/.local/bin"
mkdir -p "$cache" "$bin"
tmp=$(mktemp -d "$bin/.goodflows.XXXXXXXX")
trap 'rm -rf "$tmp"' EXIT

if [[ -f $cache/$asset ]]; then
  cp "$cache/$asset" "$tmp/archive"
else
  curl -q -fsSL --compressed --proto '=https' --retry 2 --max-time 90 -o "$tmp/archive" \
    "https://github.com/agoodway/goodflows/releases/download/v$version/$asset"
fi
if command -v sha256sum >/dev/null; then
  actual=$(sha256sum < "$tmp/archive")
else
  actual=$(shasum -a 256 < "$tmp/archive")
fi
if [[ ${actual%% *} != "$digest" ]]; then
  echo "SHA-256 mismatch for $asset; clear $cache before retrying" >&2
  exit 1
fi
tar -xzf "$tmp/archive" -C "$tmp" goodflows
chmod 755 "$tmp/goodflows"

# Exercise enforcement without loading the caller's config, credentials or reporting.
(
  cd "$tmp"
  cat > goodflows.toml <<'TOML'
require_passed = ["probe"]
[[jobs]]
name = "probe"
command = "touch executed"
condition = { shell = "test ! -f skip" }
TOML
  probe() {
    local status=0
    env -i HOME="$tmp" PATH=/usr/bin:/bin ./goodflows run --require-complete \
      --reject-overrides --no-history --json=summary > result || status=$?
    if [[ $status != "$1" ]] || ! grep -Fq "$2" result; then
      cat result >&2
      echo "GoodFlows probe expected exit $1 and $2, got exit $status" >&2
      exit 1
    fi
  }
  probe 0 '"met":true'
  rm executed
  touch skip
  probe 1 '"reason":"skipped_condition"'
  rm skip
  touch goodflows.repo.toml
  probe 2 '"code":"overrides_rejected"'
  [[ ! -e executed ]]
)

if [[ ! -f $cache/$asset ]]; then
  mv "$tmp/archive" "$cache/$asset"
fi
[[ ! -d $bin/goodflows ]] || { echo "$bin/goodflows is a directory" >&2; exit 1; }
mv -f "$tmp/goodflows" "$bin/goodflows"
if [[ -n ${GITHUB_PATH:-} ]]; then
  # Match the PATH that Actions supplies to subsequent steps.
  export PATH="$bin:$PATH"
fi
if [[ $(command -v goodflows || true) != "$bin/goodflows" ]]; then
  echo 'GoodFlows installed but not first on PATH. Run export PATH="$HOME/.local/bin:$PATH" and retry.' >&2
  exit 1
fi
installed=$(env -i HOME="$tmp" PATH="$PATH" goodflows --version)
[[ $installed == "goodflows $version" ]] || { echo "Unexpected version: $installed" >&2; exit 1; }
echo "$installed ($target): pass=0 required-skip=1 refused-override=2"
if [[ -n ${GITHUB_PATH:-} ]]; then
  printf '%s\n' "$bin" >> "$GITHUB_PATH"
fi
