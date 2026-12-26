"""Compare ExUnit counts from just check-all and raw, non-interleaved split logs.

Example: python3 scripts/goodflows/compare_summaries.py serial.log core.log web.log optional.log
This compares coverage only. Check each command's own exit status separately.
"""

import argparse
from pathlib import Path
import re


def summaries(paths):
    results = {}
    for path in paths:
        app = None
        for line in path.read_text(errors="replace").splitlines():
            line = re.sub(r"\x1b\[[0-9;]*m", "", line).strip()
            if heading := re.fullmatch(r"==> (\w+)", line):
                app = heading[1]
            elif re.fullmatch(r"\d+ .+, \d+ failures?(?:, .+)?(?: \(\d+ excluded\))?", line):
                if not app or app in results:
                    raise ValueError(f"{path}: missing or duplicate app heading for {line} ({app})")
                results[app] = line
                app = None
    return results


def compare(serial, split):
    baseline = summaries([serial])
    actual = summaries(split)
    apps = Path(__file__).resolve().parents[2] / "app/apps"
    expected = {p.parent.name for p in apps.glob("*/mix.exs")}
    if not expected or baseline.keys() != expected:
        raise ValueError(f"unexpected serial app set: {sorted(expected ^ baseline.keys())}")
    differences = [f"{app}: {baseline.get(app)} != {actual.get(app)}"
                   for app in sorted(expected | actual.keys()) if baseline.get(app) != actual.get(app)]
    if differences:
        raise ValueError("\n".join(differences))
    return baseline


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("log", type=Path)
    parser.add_argument("split", type=Path, nargs="*")
    parser.add_argument("--app", action="append", help="Require a nonempty result for each app in one group")
    args = parser.parse_args()
    try:
        if args.app and not args.split:
            results = summaries([args.log])
            if sorted(results) != sorted(args.app):
                parser.error(f"expected {args.app}, got {sorted(results)}")
            for name, counts in results.items():
                if not re.search(r"\b[1-9]\d* tests?\b", counts):
                    parser.error(f"no tests for {name}: {counts}")
        elif args.split and not args.app:
            for name, counts in sorted(compare(args.log, args.split).items()):
                print(f"{name}: {counts}")
        else:
            parser.error("provide either split logs or --app names")
    except ValueError as error:
        parser.error(str(error))
