"""Check a product change against its shared Goodbase history."""

import os
import subprocess
import sys


def git(*args):
    return subprocess.check_output(["git", *args])


def paths(*args):
    return {os.fsdecode(p) for p in git(*args).split(b"\0") if p}


def changed(base):
    return paths("diff", "--no-renames", "--name-only", "-z", base, "HEAD", "--")


def main(base, upstream):
    baseline = git("merge-base", upstream, "HEAD").decode().strip()
    shipped = paths("ls-tree", "-rz", "--name-only", baseline)
    apps = {p.split("/")[2] for p in shipped if p.startswith("app/apps/goodbase")}
    current = paths("ls-tree", "-rz", "--name-only", "HEAD")

    def present(prefix):
        return any(p.startswith(prefix) for p in current)

    protected = ["packages/", "crates/goodbase-", "sdks/swift/"]
    for app in apps:
        prefix = f"app/apps/{app}/"
        if app in ("goodbase", "goodbase_web") or present(prefix):
            protected.append(prefix)

    fixed = set()
    starter_prefixes = ["app/config/"]
    if present("clients/cli/"):
        fixed.add("clients/cli/src/commands/base.rs")

    editable = {
        "app/apps/goodbase_web/assets/js/user_app.js",
        "app/apps/goodbase_web/assets/css/user_app.css",
    }
    violations = []
    for path in sorted(changed(base) & changed(baseline)):
        if path in editable:
            continue
        starter = path in shipped and path.startswith(tuple(starter_prefixes))
        if starter or path in fixed or path.startswith(tuple(protected)):
            violations.append(path)

    for path in violations:
        print(f"Goodbase-owned file: {path!r} (see REVIEW.md)")
    return bool(violations)


if __name__ == "__main__":
    if len(sys.argv) != 3:
        sys.exit("usage: check_ownership.py <base-ref> <upstream-ref>")
    sys.exit(main(sys.argv[1], sys.argv[2]))
