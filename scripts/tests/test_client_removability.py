"""Verify optional CLI client removability and root Cargo/SDK independence."""

import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import tomllib
import unittest


REPO_ROOT = Path(__file__).resolve().parents[2]
CHECK_OWNERSHIP = REPO_ROOT / ".agents/skills/gb-setup/scripts/check_ownership.py"
COPY_IGNORE = shutil.ignore_patterns(
    "target",
    "node_modules",
    "dist",
    ".vite",
    "__pycache__",
    ".git",
    ".DS_Store",
    "*.pyc",
    "*.swp",
)


def _run(cmd, cwd):
    return subprocess.run(cmd, cwd=cwd, capture_output=True, text=True)


def _list_just_modules(output):
    modules = set()
    for line in output.splitlines():
        tokens = line.strip().split()
        if len(tokens) >= 2 and tokens[1] == "...":
            modules.add(tokens[0])
    return modules


def _assert_no_dependency_references(test_case, metadata, forbidden_fragments):
    for pkg in metadata["packages"]:
        manifest_path = Path(pkg["manifest_path"]).as_posix()
        for fragment in forbidden_fragments:
            test_case.assertNotIn(
                fragment,
                manifest_path,
                f"Package {pkg['name']} manifest references forbidden path {fragment}: {manifest_path}",
            )
        for dep in pkg.get("dependencies", []):
            dep_path = dep.get("path")
            if dep_path:
                dep_posix = Path(dep_path).as_posix()
                for fragment in forbidden_fragments:
                    test_case.assertNotIn(
                        fragment,
                        dep_posix,
                        f"Dependency {dep['name']} of {pkg['name']} references forbidden path {fragment}: {dep_posix}",
                    )


class ClientRemovabilityTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls._tmp = tempfile.TemporaryDirectory(prefix="goodbase-removability-")
        cls.template_root = Path(cls._tmp.name) / "template"
        cls.template_root.mkdir()

        for filename in ("justfile", "Cargo.toml", "Cargo.lock"):
            src = REPO_ROOT / filename
            if src.exists():
                shutil.copy2(src, cls.template_root / filename)

        for dirname in ("crates", "clients/cli"):
            shutil.copytree(
                REPO_ROOT / dirname,
                cls.template_root / dirname,
                ignore=COPY_IGNORE,
            )

        for rel in (
            "app/apps/goodbase/mix.exs",
            "app/apps/goodbase_web/mix.exs",
            "app/config/config.exs",
        ):
            src = REPO_ROOT / rel
            dst = cls.template_root / rel
            dst.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(src, dst)

        cls._git(cls.template_root, "init", "-q", "-b", "product")
        cls._git(cls.template_root, "config", "user.name", "Test")
        cls._git(cls.template_root, "config", "user.email", "test@example.org")
        cls._git(cls.template_root, "add", ".")
        cls._git(cls.template_root, "commit", "-qm", "upstream baseline")
        cls._git(cls.template_root, "branch", "upstream")

    @classmethod
    def tearDownClass(cls):
        cls._tmp.cleanup()

    @staticmethod
    def _git(cwd, *args):
        result = _run(["git", *args], cwd=cwd)
        if result.returncode != 0:
            raise AssertionError(
                f"git {' '.join(args)} failed ({result.returncode}): {result.stderr}{result.stdout}"
            )
        return result

    def test_01_keep_cli(self):
        with tempfile.TemporaryDirectory(prefix="goodbase-keep-cli-") as tmp:
            repo = Path(tmp) / "repo"
            shutil.copytree(self.template_root, repo)

            just_res = _run(["just", "--list"], cwd=repo)
            self.assertEqual(
                just_res.returncode,
                0,
                f"just --list failed with cli present:\n{just_res.stderr}\n{just_res.stdout}",
            )
            self.assertIn("cli", _list_just_modules(just_res.stdout))

            cli_meta_res = _run(
                ["cargo", "metadata", "--no-deps", "--format-version", "1"],
                cwd=repo / "clients/cli",
            )
            self.assertEqual(cli_meta_res.returncode, 0, cli_meta_res.stderr)
            cli_meta = json.loads(cli_meta_res.stdout)
            cli_pkg_names = {pkg["name"] for pkg in cli_meta["packages"]}
            self.assertEqual(cli_pkg_names, {"goodbase"})

    def test_02_remove_cli(self):
        with tempfile.TemporaryDirectory(prefix="goodbase-remove-cli-") as tmp:
            repo = Path(tmp) / "repo"
            shutil.copytree(self.template_root, repo)

            shutil.rmtree(repo / "clients/cli")
            self._git(repo, "add", "-A")
            self._git(repo, "commit", "-qm", "remove cli")

            just_res = _run(["just", "--list"], cwd=repo)
            self.assertEqual(
                just_res.returncode,
                0,
                f"just --list failed after removing cli:\n{just_res.stderr}\n{just_res.stdout}",
            )
            self.assertNotIn("cli", _list_just_modules(just_res.stdout))

            ownership_res = _run(
                [sys.executable, "-B", str(CHECK_OWNERSHIP), "HEAD^1", "upstream"],
                cwd=repo,
            )
            self.assertEqual(
                ownership_res.returncode,
                0,
                f"check_ownership.py flagged deletion of cli:\n"
                f"{ownership_res.stdout}{ownership_res.stderr}",
            )
            self.assertEqual(ownership_res.stdout.strip(), "")

            root_cargo = tomllib.loads((repo / "Cargo.toml").read_text(encoding="utf-8"))
            members = root_cargo.get("workspace", {}).get("members", [])
            self.assertEqual(set(members), {"crates/goodbase-client", "crates/app-client"})
            for member in members:
                self.assertFalse(member.startswith("clients/"))

            root_meta_res = _run(
                ["cargo", "metadata", "--no-deps", "--format-version", "1"],
                cwd=repo,
            )
            self.assertEqual(root_meta_res.returncode, 0, root_meta_res.stderr)
            root_meta = json.loads(root_meta_res.stdout)
            root_pkg_names = {pkg["name"] for pkg in root_meta["packages"]}
            self.assertEqual(root_pkg_names, {"goodbase-client", "app-client"})
            _assert_no_dependency_references(self, root_meta, ["/clients/cli"])


if __name__ == "__main__":
    unittest.main()
