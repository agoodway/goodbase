#!/usr/bin/env bash
# Sync skills/security-audit from https://github.com/cloudflare/security-audit-skill
# into .agents/skills/security-audit and link it under .claude/skills/security-audit.
set -euo pipefail

DEFAULT_REPO_URL="https://github.com/cloudflare/security-audit-skill.git"
REPO_URL="${SECURITY_AUDIT_SKILL_REPO:-$DEFAULT_REPO_URL}"
SKILL_SUBPATH="skills/security-audit"

usage() {
  cat <<'EOF'
Usage: sync_security_audit_skill.sh [ref]

Sync skills/security-audit from cloudflare/security-audit-skill into:
  .agents/skills/security-audit
  .claude/skills/security-audit -> ../../.agents/skills/security-audit

Arguments:
  ref    Optional branch, tag, or commit SHA to sync (defaults to upstream HEAD)

Environment:
  SECURITY_AUDIT_SKILL_REPO  Override the upstream git repository URL or path
EOF
}

ref=""
if [ "$#" -gt 1 ]; then
  usage >&2
  exit 1
elif [ "$#" -eq 1 ]; then
  case "$1" in
    -h|--help)
      usage
      exit 0
      ;;
    -*)
      printf 'Error: unknown option: %s\n' "$1" >&2
      usage >&2
      exit 1
      ;;
    *)
      ref="$1"
      ;;
  esac
fi

if ! command -v git >/dev/null 2>&1; then
  printf 'Error: git is required to sync the security-audit skill.\n' >&2
  exit 1
fi

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
skills_dir="$repo_root/.agents/skills"
target_dir="$skills_dir/security-audit"
claude_skills_dir="$repo_root/.claude/skills"
claude_link="$claude_skills_dir/security-audit"

tmp_dir=""
staging=""
backup_dir=""

cleanup() {
  if [ -n "$backup_dir" ] && [ -e "$backup_dir/prev" ] && [ ! -e "$target_dir" ] && [ ! -L "$target_dir" ]; then
    mv -- "$backup_dir/prev" "$target_dir" || true
  fi
  if [ -n "$backup_dir" ] && [ -e "$backup_dir" ]; then
    rm -rf -- "$backup_dir"
  fi
  if [ -n "$staging" ] && [ -e "$staging" ]; then
    rm -rf -- "$staging"
  fi
  if [ -n "$tmp_dir" ] && [ -e "$tmp_dir" ]; then
    rm -rf -- "$tmp_dir"
  fi
}
trap cleanup EXIT

tmp_dir="$(mktemp -d)"
clone_dir="$tmp_dir/repo"

if [ -z "$ref" ]; then
  git clone --depth 1 --quiet -- "$REPO_URL" "$clone_dir"
else
  git init --quiet "$clone_dir"
  git -C "$clone_dir" remote add origin -- "$REPO_URL"
  if git -C "$clone_dir" fetch --depth 1 --quiet origin -- "$ref" 2>/dev/null; then
    git -C "$clone_dir" checkout --quiet FETCH_HEAD
  else
    # Fall back to a full fetch for short SHAs or unadvertised commits.
    git -C "$clone_dir" fetch --quiet origin
    git -C "$clone_dir" checkout --quiet --detach "$ref"
  fi
fi

source_dir="$clone_dir/$SKILL_SUBPATH"
if [ ! -d "$source_dir" ] || [ ! -f "$source_dir/SKILL.md" ]; then
  printf 'Error: %s/SKILL.md not found in %s\n' "$SKILL_SUBPATH" "$REPO_URL" >&2
  exit 1
fi

commit_sha="$(git -C "$clone_dir" rev-parse HEAD)"
short_sha="$(git -C "$clone_dir" rev-parse --short HEAD)"

mkdir -p -- "$skills_dir"
staging="$(mktemp -d "$skills_dir/.security-audit.staging.XXXXXXXX")"
# Resolve symlinks so the synced skill is self-contained and matches upstream's install guidance.
cp -RpL -- "$source_dir/." "$staging/"
if [ -f "$clone_dir/LICENSE" ] && [ ! -e "$staging/LICENSE" ]; then
  cp -p -- "$clone_dir/LICENSE" "$staging/LICENSE"
fi

if [ -e "$target_dir" ] || [ -L "$target_dir" ]; then
  backup_dir="$(mktemp -d "$skills_dir/.security-audit.backup.XXXXXXXX")"
  mv -- "$target_dir" "$backup_dir/prev"
fi

mv -- "$staging" "$target_dir"
staging=""

if [ -n "$backup_dir" ]; then
  rm -rf -- "$backup_dir"
  backup_dir=""
fi

mkdir -p -- "$claude_skills_dir"
if [ -L "$claude_link" ] || [ -e "$claude_link" ]; then
  rm -rf -- "$claude_link"
fi
ln -s -- "../../.agents/skills/security-audit" "$claude_link"

printf 'Synced security-audit skill (%s / %s) from %s\n' "$short_sha" "$commit_sha" "$REPO_URL"
printf '  - .agents/skills/security-audit\n'
printf '  - .claude/skills/security-audit -> ../../.agents/skills/security-audit\n'
