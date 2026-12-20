from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest


CHECK = Path(__file__).resolve().parents[2] / ".agents/skills/gb-setup/scripts/check_ownership.py"
CORE = "app/apps/goodbase/lib/core.ex"
OPTIONAL = "app/apps/goodbase_support/mix.exs"


class OwnershipTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.git("init", "-q", "-b", "product")
        self.git("config", "user.name", "Test")
        self.git("config", "user.email", "test@example.org")
        self.write(CORE, OPTIONAL, "app/config/dev.exs", "clients/cli/src/commands/base.rs")
        self.commit()
        self.git("branch", "upstream")

    def git(self, *args):
        subprocess.run(["git", *args], cwd=self.root, check=True)

    def write(self, *paths):
        for name in paths:
            path = self.root / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text("new content\n")

    def commit(self):
        self.git("add", ".")
        self.git("commit", "-qm", "fixture")

    def check(self, expected):
        result = subprocess.run(
            [sys.executable, CHECK, "HEAD^1", "upstream"],
            cwd=self.root, capture_output=True, text=True,
        )
        self.assertEqual(result.returncode, expected, result.stderr + result.stdout)
        return result.stdout

    def test_product_extensions_and_optional_removal(self):
        (self.root / OPTIONAL).unlink()
        self.write(
            "app/config/user_app.dev.exs",
            "app/apps/goodbase_web/assets/js/user_app.js",
            "clients/cli/src/commands/app.rs",
            "crates/app-client/src/orders.rs",
        )
        self.commit()
        self.check(0)

    def test_nested_extracted_client_templates_are_product_owned(self):
        self.write(
            "clients/astro/src/pages/index.astro",
            "clients/extension/src/entrypoints/popup/main.tsx",
            "clients/web/src/base/app.tsx",
            "clients/web/src/main.tsx",
            "clients/web/src/routes/accounts.$accountSlug.tsx",
            "clients/ios/Starter/Base/Home.swift",
            "clients/ios/Starter/project.yml",
            "clients/desktop/src/main.rs",
            "clients/desktop/src/base/shell.rs",
            "clients/desktop/justfile",
        )
        self.commit()
        self.check(0)

    def test_rename_deletion_and_protected_additions(self):
        (self.root / CORE).rename(self.root / "moved.ex")
        for name in (
            "packages/api-client/openapi.json",
            "packages/ui/new.ts",
            "clients/cli/src/commands/base.rs",
            "sdks/swift/Sources/GoodBaseMobile/Sync.swift",
            "app/apps/goodbase_support/extra.ex",
            "app/config/dev.exs",
        ):
            path = self.root / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text("modified content\n")
        (self.root / OPTIONAL).unlink()
        self.commit()
        output = self.check(1)
        for name in (
            CORE,
            OPTIONAL,
            "packages/ui/new.ts",
            "openapi.json",
            "base.rs",
            "sdks/swift/Sources/GoodBaseMobile/Sync.swift",
            "app/config/dev.exs",
        ):
            self.assertIn(name, output)

    def test_upstream_import_and_local_edit(self):
        self.git("switch", "-q", "upstream")
        (self.root / CORE).write_text("upstream change")
        self.commit()
        self.git("switch", "-q", "product")
        self.git("merge", "-q", "--no-ff", "upstream", "-m", "update")
        self.check(0)
        (self.root / CORE).write_text("local change")
        self.commit()
        self.assertIn(CORE, self.check(1))

    def seed_upstream_and_sync(self, *paths):
        self.git("switch", "-q", "upstream")
        self.write(*paths)
        self.commit()
        self.git("switch", "-q", "product")
        self.git("merge", "-q", "--no-ff", "upstream", "-m", "sync upstream")

    def test_shared_sdk_and_goodbase_crate_protected_edits_fail(self):
        self.seed_upstream_and_sync(
            "crates/goodbase-client/src/lib.rs",
            "crates/goodbase-gpui/src/lib.rs",
            "sdks/swift/Sources/GoodBaseMobile/Sync.swift",
        )
        protected_paths = (
            "crates/goodbase-client/src/lib.rs",
            "crates/goodbase-client/src/extra.rs",
            "crates/goodbase-gpui/src/lib.rs",
            "crates/goodbase-gpui/src/extra.rs",
            "sdks/swift/Sources/GoodBaseMobile/Sync.swift",
        )
        for path in protected_paths:
            target = self.root / path
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_text("forbidden edit\n")
        self.commit()
        output = self.check(1)
        for path in protected_paths:
            self.assertIn(path, output)

    def test_removing_cli_directory_passes(self):
        self.seed_upstream_and_sync(
            "clients/cli/Cargo.toml",
            "clients/cli/src/commands/base.rs",
        )
        shutil.rmtree(self.root / "clients/cli")
        self.commit()
        self.check(0)


if __name__ == "__main__":
    unittest.main()
