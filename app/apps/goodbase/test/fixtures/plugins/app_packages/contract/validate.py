"""Run python3 validate.py SUFFIX ROOT [baseline|fresh|upgrade|excluded|removed]."""

import argparse
import json
import math
from pathlib import Path

SCENARIOS = ("fresh", "upgrade", "excluded", "removed")
PROFILES = ("minimal", "expanded", "peer_absent", "peer_present", "override_false")
ARRAYS = ("selected_keys", "consumers", "routes", "permissions", "hooks", "assets", "migrations")


def require(condition, location):
    if not condition:
        raise ValueError(f"Invalid fixture at {location}")


def unique(pairs):
    result = dict(pairs)
    require(len(result) == len(pairs), "duplicate JSON key")
    return result


def observations(rows, suffix, location):
    require(isinstance(rows, dict) and rows.keys() == set(PROFILES), location)
    for profile, row in rows.items():
        path = f"{location}/{profile}"
        require(isinstance(row, dict) and row.keys() == {*ARRAYS, "suffix", "profile", "assertions"}, path)
        require(row["suffix"] == suffix and row["profile"] == profile, path)
        for field in ARRAYS:
            items = row[field]
            require(isinstance(items, list)
                    and all(isinstance(s, str) and s and s == s.strip() for s in items)
                    and items == sorted(set(items)), f"{path}/{field}")
        checks = row["assertions"]
        require(isinstance(checks, dict) and checks and all(
            key.strip() and not isinstance(value, (list, dict))
            and (not isinstance(value, float) or math.isfinite(value))
            for key, value in checks.items()), f"{path}/assertions")


def read(suffix, root, name):
    data = json.loads((root / f"{name}.json").read_text(), object_pairs_hook=unique)
    if name == "baseline":
        require(isinstance(data, dict) and data.keys() == set(SCENARIOS), name)
        for scenario, rows in data.items():
            observations(rows, suffix, f"baseline/{scenario}")
    else:
        observations(data, suffix, name)
    return data


def compare(suffix, root):
    expected = read(suffix, root, "baseline")
    for scenario in SCENARIOS:
        actual = read(suffix, root, scenario)
        for profile, row in actual.items():
            for key, value in row.items():
                previous = expected[scenario][profile][key]
                if json.dumps(value, sort_keys=True) != json.dumps(previous, sort_keys=True):
                    raise ValueError(f"Mismatch at {suffix}/{scenario}/{profile}/{key}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("suffix")
    parser.add_argument("root", type=Path)
    parser.add_argument("name", nargs="?", choices=("baseline", *SCENARIOS))
    args = parser.parse_args()
    if args.name:
        read(args.suffix, args.root, args.name)
    else:
        compare(args.suffix, args.root)
