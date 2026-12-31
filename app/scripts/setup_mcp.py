"""Configure checkout-local MCP servers without executing the configured binary."""

import argparse
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile

if sys.version_info >= (3, 11):
    import tomllib

ROOT = Path(__file__).resolve().parents[2]
TARGETS = {
    "codex": (Path(".codex/config.toml"), "mcp_servers"),
    "grok": (Path(".grok/config.toml"), "mcp_servers"),
    "amp": (Path(".amp/settings.json"), "amp.mcpServers"),
    "claude": (Path(".mcp.json"), "mcpServers"),
    "antigravity": (Path(".agents/mcp_config.json"), "mcpServers"),
}
ALIASES = {"goodbase_tidewave", "tidewave", "tidewave-worktree"}
LOCAL_URL = re.compile(r"http://127[.]0[.]0[.]1:[0-9]{1,5}/tidewave/mcp")


def options():
    parser = argparse.ArgumentParser(prog="just mcp", allow_abbrev=False)
    for client, (path, _) in TARGETS.items():
        parser.add_argument("--" + client, action="store_true", help=f"Configure {path}")
    parser.add_argument("--all", action="store_true", help="Select all five clients")
    parser.add_argument("--tidewave", action="store_true", help="Enable development eval and SQL tools")
    parser.add_argument("--runtime", type=Path, metavar="ABSOLUTE_BINARY", help="Add Goodbase Runtime using this goodbase CLI binary")
    parser.add_argument("--dry-run", action="store_true", help="Name the files that would change without writing them")
    parser.add_argument("--from-env", action="store_true", help=argparse.SUPPRESS)
    args = parser.parse_args()
    clients = [name for name in TARGETS if args.all or getattr(args, name)]
    if args.from_env:
        if clients or args.runtime or args.tidewave:
            parser.error("--from-env cannot be combined with client or server flags")
        selected = os.getenv("GOODBASE_TIDEWAVE_CLIENTS", "")
        if not selected:
            return args, []
        clients = selected.split(",")
        if not set(clients) <= TARGETS.keys():
            parser.error("expected comma-separated client names: " + ", ".join(TARGETS))
        args.tidewave = True
    if not clients or not (args.tidewave or args.runtime):
        parser.error("select clients and specify --tidewave and/or --runtime ABSOLUTE_BINARY")
    return args, clients


def git(*argv):
    return subprocess.check_output(["git", *argv])


def tidewave_url():
    port = subprocess.check_output(["bash", "app/scripts/dev_port.sh"]).removesuffix(b"\n")
    if not re.fullmatch(rb"[0-9]{1,5}", port) or not 1 <= int(port) <= 65535:
        raise ValueError("expected a numeric Phoenix PORT between 1 and 65535")

    url = f"http://127.0.0.1:{int(port)}/tidewave/mcp"
    # Read siblings' saved settings with this checkout's helper and no shell override.
    records = git("worktree", "list", "--porcelain", "-z").split(b"\0")
    for record in records:
        if not record.startswith(b"worktree "):
            continue
        tree = Path(os.fsdecode(record[9:])).resolve()
        if tree == ROOT or not (tree / "app").is_dir():
            continue
        other = subprocess.check_output(
            ["bash", "-c", 'unset PORT; source "$1"; dev_port', "bash",
             ROOT / "app/scripts/branch_db_env.sh"], cwd=tree / "app")
        # Shell overrides can leave a client pointing at a different port.
        if (other.isdigit() and int(other) == int(port)) or saved_target(tree, url):
            raise ValueError(f"PORT {int(port)} also belongs to {tree}. Assign a unique dev port.")
    return url


def saved_target(tree, url):
    for relative, _ in TARGETS.values():
        path = tree / relative
        if path.parent.is_symlink() or path.is_symlink() or not path.is_file():
            continue
        if url.encode() in path.read_bytes():
            return True
    return False


def unique_object(pairs):
    obj = dict(pairs)
    if len(obj) != len(pairs):
        raise ValueError("duplicate JSON key")
    return obj


def tidewave_entry(client, servers, url):
    default = "tidewave-worktree" if client in ("claude", "antigravity") else "tidewave"
    existing = ALIASES.intersection(servers)
    if len(existing) > 1:
        raise ValueError("multiple Tidewave entries, resolve duplicates first")
    name = next(iter(existing), default)
    field = "serverUrl" if client == "antigravity" else "url"
    entry = {field: url}
    if client == "claude":
        entry["type"] = "http"
    if existing:
        old = servers[name]
        if (not isinstance(old, dict) or "command" in old
                or old.get("type", "http") != "http"
                or not LOCAL_URL.fullmatch(str(old.get(field, "")))):
            raise ValueError(f"conflicting {name} server")
    return name, entry


def render_toml(text, key, name, entry, existing):
    if not existing:
        text += f"\n[{key}.{name}]\n"
        for field, value in entry.items():
            text += f"{field} = {json.dumps(value, ensure_ascii=False)}\n"
        return text

    # Only replace a literal URL in the selected table. Verify the entire
    # parsed document against the expected change before accepting this edit.
    lines = text.splitlines(keepends=True)
    active = False
    for i, line in enumerate(lines):
        if line.lstrip().startswith("["):
            active = line.partition("#")[0].strip() == f"[{key}.{name}]"
        elif active and re.match(r"^\s*url\s*=", line):
            lines[i] = LOCAL_URL.sub(entry["url"], line, count=1)
            break
    return "".join(lines)


def prepare(client, url, runtime):
    path, key = TARGETS[client]
    if path.parent.is_symlink() or path.is_symlink() or (path.exists() and not path.is_file()):
        raise ValueError(f"unsafe config path {path}")
    if git("ls-files", "--", str(path)):
        raise ValueError(f"refusing to modify tracked {path}")
    if client == "amp" and os.path.lexists(path.with_suffix(".jsonc")):
        raise ValueError("resolve existing .amp/settings.jsonc manually")

    toml = path.suffix == ".toml"
    text = path.read_bytes().decode() if path.exists() else ("" if toml else "{}")
    config = tomllib.loads(text) if toml else json.loads(text, object_pairs_hook=unique_object)
    if not isinstance(config, dict) or not isinstance(config.setdefault(key, {}), dict):
        raise ValueError(f"expected an object containing {key}")
    servers = config[key]
    additions = {}
    if url:
        name, entry = tidewave_entry(client, servers, url)
        additions[name] = entry
    if runtime:
        entry = dict(runtime, type="stdio") if client == "claude" else runtime
        if "goodbase_runtime" in servers:
            old = servers["goodbase_runtime"]
            if (not isinstance(old, dict) or "url" in old or "serverUrl" in old
                    or old.get("type", "stdio") != "stdio"
                    or any(old.get(k) != v for k, v in runtime.items())):
                raise ValueError("conflicting goodbase_runtime, review the existing entry")
        else:
            additions["goodbase_runtime"] = entry

    changed = False
    for name, entry in additions.items():
        if name in servers and entry.items() <= servers[name].items():
            continue
        if toml:
            text = render_toml(text, key, name, entry, name in servers)
        servers.setdefault(name, {}).update(entry)
        changed = True
    if not changed:
        return None
    if not toml:
        return json.dumps(config, indent=2, allow_nan=False) + "\n"
    if tomllib.loads(text) != config:
        raise ValueError("cannot safely update the TOML server table")
    return text


def replace(path, text):
    path.parent.mkdir(mode=0o700, exist_ok=True)
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as temp:
        try:
            temp.write(text.encode())
            temp.close()
            os.replace(temp.name, path)
        finally:
            Path(temp.name).unlink(missing_ok=True)


def main():
    args, clients = options()
    if not clients:
        return
    if sys.version_info < (3, 11):
        if args.from_env:
            print("Skipping MCP setup, Python 3.11+ required", file=sys.stderr)
            return
        raise ValueError("Python 3.11+ required")
    os.chdir(ROOT)
    if git("rev-parse", "--show-toplevel").removesuffix(b"\n") != os.fsencode(ROOT):
        raise ValueError("expected a Goodbase checkout root")
    url = tidewave_url() if args.tidewave else None
    runtime = None
    if args.runtime:
        binary = args.runtime
        if not binary.is_absolute() or not binary.is_file() or not os.access(binary, os.X_OK):
            raise ValueError("--runtime requires an existing absolute executable path")
        binary = binary.resolve()
        if "${" in str(ROOT) or "${" in str(binary):
            raise ValueError("MCP paths cannot contain variable substitutions")
        runtime = {"command": str(binary), "args": ["runtime", "mcp", "--worktree", str(ROOT)]}

    changes = {}
    for client in clients:
        path, _ = TARGETS[client]
        try:
            changes[path] = prepare(client, url, runtime)
        except ValueError as error:
            raise ValueError(f"{path}: {error}") from error
    if url:
        print("Tidewave", url)
    if runtime:
        print("Runtime", json.dumps(runtime))
    for path, text in changes.items():
        if text is None:
            print("Unchanged", path)
        elif args.dry_run:
            print("Would update", path)
        else:
            replace(path, text)
            print("Updated", path)


if __name__ == "__main__":
    try:
        main()
    except (ValueError, OSError, subprocess.CalledProcessError) as error:
        sys.exit(f"MCP setup failed: {error}")
