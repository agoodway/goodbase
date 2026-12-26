#!/usr/bin/env bash
# bash scripts/tests/goodflows_bootstrap.sh [directory containing all four release archives]
# Without a directory, fetch the public release. Never use the caller's home or credentials.
set -euo pipefail
installer="$(cd "$(dirname "$0")/.." && pwd)/install_goodflows.sh"
home=$(mktemp -d "${TMPDIR:-/tmp}/bootstrap.XXXXXXXX")
trap 'rm -rf "$home"' EXIT
bin="$home/.local/bin"
tools="$home/tools"
mkdir "$tools"
path="$bin:$tools:/usr/bin:/bin"
install_cli() {
  env -i HOME="$home" PATH="$path" RELEASES="${releases:-}" "$@" bash "$installer"
}
releases=${1:-}
cat > "$tools/curl" <<'SH'
#!/bin/bash
set -eu
url=${!#}
echo "$url" >> "$HOME/downloads"
if [[ -z $RELEASES ]]; then exec /usr/bin/curl "$@"; fi
while [[ $1 != -o ]]; do shift; done
cp "$RELEASES/${url##*/}" "$2"
SH
chmod +x "$tools/curl"

install_cli
echo 'exit 99' > "$bin/goodflows"
install_cli
[[ $(wc -l < "$home/downloads") -eq 1 ]]
echo 'echo stale > "$HOME/stale"; exit 99' > "$tools/goodflows"
chmod +x "$tools/goodflows"
if install_cli PATH="$tools:$path" 2> "$home/error"; then exit 1; fi
grep -F 'not first on PATH' "$home/error"
[[ ! -e $home/stale ]]

for event in push pull_request; do
  install_cli PATH="$tools:/usr/bin:/bin" GITHUB_ACTIONS=true GITHUB_EVENT_NAME="$event" GITHUB_PATH="$home/github_path"
  [[ $(tail -1 "$home/github_path") == "$bin" ]]
done
[[ $(wc -l < "$home/downloads") -eq 3 ]]

cache="$home/.cache/goodflows-bootstrap"
archive=("$cache"/local/*/*.tar.gz)
printf 'corrupt' > "${archive[0]}"
printf '#!/bin/sh\ntouch "$HOME/extracted"\nexit 42\n' > "$tools/tar"
chmod +x "$tools/tar"
if install_cli 2> "$home/error"; then exit 1; fi
grep -F 'SHA-256 mismatch' "$home/error"
[[ ! -e $home/extracted ]]

# Stop at tar: each platform must select and verify its real archive before extraction.
printf '#!/bin/sh\ncase $1 in -s) echo "$OS";; -m) echo "$ARCH";; esac\n' > "$tools/uname"
chmod +x "$tools/uname"
platform() {
  local status=0
  install_cli OS="$1" ARCH="$2" XDG_CACHE_HOME="$home/$3" || status=$?
  [[ $status == 42 ]]
  [[ $(tail -1 "$home/downloads") == "https://github.com/agoodway/goodflows/releases/download/v0.18.0/goodflows-v0.18.0-$3.tar.gz" ]]
  echo "Verified $3"
}
platform Linux x86_64 x86_64-unknown-linux-gnu
platform Linux aarch64 aarch64-unknown-linux-gnu
platform Darwin x86_64 x86_64-apple-darwin
platform Darwin arm64 aarch64-apple-darwin
if install_cli OS=Linux ARCH=riscv64 2> "$home/error"; then exit 1; fi
grep -F 'Unsupported GoodFlows platform' "$home/error"
