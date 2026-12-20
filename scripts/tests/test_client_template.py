import json
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
SCRIPT = REPO_ROOT / "scripts" / "test_client_template.sh"


class TestClientTemplateHarness(unittest.TestCase):
    def test_positive_fixture_passes_in_isolation(self):
        with tempfile.TemporaryDirectory() as tmp:
            cand = Path(tmp) / "good-fixture"
            cand.mkdir()
            (cand / "package.json").write_text(
                json.dumps({"name": "good-fixture", "version": "0.1.0", "private": True})
            )
            (cand / "math.test.ts").write_text(
                'import { expect, test } from "bun:test";\ntest("local only", () => { expect(1 + 1).toBe(2); });\n'
            )

            res = subprocess.run(
                ["bash", str(SCRIPT), "fixture", str(cand)],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
            self.assertIn("ISOLATED_TEMPLATE_CHECK_PASSED: fixture", res.stdout)

    def test_negative_fixture_with_parent_relative_dependency_fails(self):
        with tempfile.TemporaryDirectory() as tmp:
            sibling = Path(tmp) / "sibling-pkg"
            sibling.mkdir()
            (sibling / "package.json").write_text(
                json.dumps({"name": "sibling-pkg", "version": "0.1.0", "main": "index.js"})
            )
            (sibling / "index.js").write_text("export const x = 1;\n")

            cand = Path(tmp) / "bad-fixture"
            cand.mkdir()
            (cand / "package.json").write_text(
                json.dumps(
                    {
                        "name": "bad-fixture",
                        "version": "0.1.0",
                        "private": True,
                        "dependencies": {"sibling-pkg": "file:../sibling-pkg"},
                    }
                )
            )
            (cand / "index.test.ts").write_text(
                'import { expect, test } from "bun:test";\nimport { x } from "sibling-pkg";\ntest("x", () => expect(x).toBe(1));\n'
            )

            res = subprocess.run(
                ["bash", str(SCRIPT), "fixture", str(cand)],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertNotEqual(res.returncode, 0, "expected parent-relative dependency to fail in isolation")

    def test_rejects_symlink_escaping_candidate(self):
        with tempfile.TemporaryDirectory() as tmp:
            outside = Path(tmp) / "secret.txt"
            outside.write_text("outside")
            cand = Path(tmp) / "symlink-fixture"
            cand.mkdir()
            (cand / "package.json").write_text(json.dumps({"name": "symlink-fixture", "version": "0.1.0"}))
            os.symlink(outside, cand / "escape.txt")

            res = subprocess.run(
                ["bash", str(SCRIPT), "fixture", str(cand)],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertNotEqual(res.returncode, 0)
            self.assertIn("symlink escapes candidate root", res.stderr)


if __name__ == "__main__":
    unittest.main()
