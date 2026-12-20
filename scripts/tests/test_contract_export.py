"""Tests for backend client/plugin contract exporter scripts."""

from __future__ import annotations

import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
EXPORT_CLIENT = REPO_ROOT / "scripts" / "export_client_contract.sh"
EXPORT_PLUGIN = REPO_ROOT / "scripts" / "export_plugin_contract.sh"


class ContractExporterScriptTests(unittest.TestCase):
    def test_exporters_exist_and_validate_usage(self) -> None:
        self.assertTrue(EXPORT_CLIENT.is_file())
        self.assertTrue(EXPORT_PLUGIN.is_file())

        res_client = subprocess.run(
            ["bash", str(EXPORT_CLIENT)], capture_output=True, text=True
        )
        self.assertNotEqual(res_client.returncode, 0)
        self.assertIn("Usage:", res_client.stderr)

        res_plugin = subprocess.run(
            ["bash", str(EXPORT_PLUGIN)], capture_output=True, text=True
        )
        self.assertNotEqual(res_plugin.returncode, 0)
        self.assertIn("Usage:", res_plugin.stderr)

    def test_unknown_plugin_export_preserves_existing_output(self) -> None:
        with tempfile.TemporaryDirectory(prefix="gb_plugin_export_test_") as tmp:
            out = Path(tmp) / "bundle"
            out.mkdir()
            sentinel = out / "sentinel.txt"
            sentinel.write_text("keep-me\n", encoding="utf-8")

            res = subprocess.run(
                ["bash", str(EXPORT_PLUGIN), "nonexistent.plugin", str(out)],
                capture_output=True,
                text=True,
            )
            self.assertNotEqual(res.returncode, 0)
            self.assertEqual(sentinel.read_text(encoding="utf-8"), "keep-me\n")


if __name__ == "__main__":
    unittest.main()
