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
            elif re.fullmatch(r"\d+ .+, \d+ failures?(?:, .+)?", line):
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
    parser.add_argument("serial", type=Path)
    parser.add_argument("split", type=Path, nargs="+")
    args = parser.parse_args()
    try:
        for name, counts in sorted(compare(args.serial, args.split).items()):
            print(f"{name}: {counts}")
    except ValueError as error:
        parser.error(str(error))
