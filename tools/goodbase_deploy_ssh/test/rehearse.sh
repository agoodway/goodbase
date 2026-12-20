#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
umask 077
mkdir -p tmp
root=$(mktemp -d "$PWD/tmp/ssh.XXXXXXXX")
cleanup() {
  if [[ -n ${server:-} ]]; then kill "$server" 2>/dev/null || true; wait "$server" || true; fi
  if [[ -n ${agent:-} ]]; then kill "$agent" 2>/dev/null || true; fi
  rm -rf -- "$root"
}
server=
agent=
trap cleanup EXIT
port=${PORT:-49106}
[[ $port =~ ^[0-9]+$ && $port -gt 1024 && $port -lt 65536 ]]
for key in server client; do
  ssh-keygen -q -t ed25519 -N '' -f "$root/$key"
done
eval "$(ssh-agent -s)" >/dev/null
agent=$SSH_AGENT_PID
ssh-add -q "$root/client"
printf '[127.0.0.1]:%s %s\n' "$port" "$(cat "$root/server.pub")" >"$root/known_hosts"
cat >"$root/command" <<'SH'
#!/usr/bin/env bash
set -eu
cd "$(dirname "$0")/host"
[[ $SSH_ORIGINAL_COMMAND =~ ^goodbase-ssh\ ([A-Za-z0-9_-]+)$ ]]
export PATH="$PWD"
exec /usr/bin/python3 host.py "${BASH_REMATCH[1]}"
SH
chmod +x "$root/command"
cat >"$root/config" <<CONF
ListenAddress 127.0.0.1
Port $port
HostKey $root/server
PidFile $root/pid
AuthorizedKeysFile $root/client.pub
AuthenticationMethods publickey
PasswordAuthentication no
KbdInteractiveAuthentication no
AllowUsers $(id -un)
DisableForwarding yes
PermitTTY no
ForceCommand $root/command
CONF
"$(command -v sshd)" -D -e -f "$root/config" 2>"$root/log" &
server=$!
for i in {1..50}; do
  if [[ -s $root/pid ]]; then break; fi
  sleep .05
done
[[ -s $root/pid ]] || { cat "$root/log"; exit 1; }
GB_LOOPBACK="$root" PORT="$port" HEX_OFFLINE=1 mix test --only loopback || { cat "$root/log"; exit 1; }
