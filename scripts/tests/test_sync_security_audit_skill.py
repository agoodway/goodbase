"""Run with python3 -m unittest discover -s scripts/tests (no network needed)."""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


SCRIPT = Path(__file__).resolve().parents[1] / "sync_security_audit_skill.sh"


class SyncSecurityAuditSkillTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)

        self.upstream = self.root / "upstream repo"
        self.repo = self.root / "target repo"

        self.git("init", "-b", "main", str(self.upstream))
        self.write_upstream("LICENSE", "MIT License\n")
        self.write_upstream("skills/security-audit/SKILL.md", "---\nname: security-audit\n---\nv1\n")
        helper = self.write_upstream("skills/security-audit/validate.cjs", "#!/usr/bin/env node\n")
        helper.chmod(0o755)
        self.write_upstream("skills/security-audit/shared.txt", "resolved content\n")
        link = self.upstream / "skills/security-audit/nested/linked.txt"
        link.parent.mkdir(parents=True, exist_ok=True)
        link.symlink_to("../shared.txt")
        self.write_upstream("skills/security-audit/obsolete.md", "remove on v2\n")
        self.v1_sha = self.commit_upstream("Initial v1")
        self.git("-C", str(self.upstream), "tag", "v1.0.0")

        # Prepare a v2 commit on main that updates SKILL.md and removes obsolete.md.
        self.write_upstream("skills/security-audit/SKILL.md", "---\nname: security-audit\n---\nv2\n")
        (self.upstream / "skills/security-audit/obsolete.md").unlink()
        self.v2_sha = self.commit_upstream("Update to v2")

        # Install the script into a simulated target repo.
        scripts = self.repo / "scripts"
        scripts.mkdir(parents=True)
        self.script = scripts / SCRIPT.name
        shutil.copy2(SCRIPT, self.script)

    def git(self, *args):
        return subprocess.run(["git", *args], check=True, capture_output=True, text=True)

    def write_upstream(self, rel_path, content):
        target = self.upstream / rel_path
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(content)
        return target

    def commit_upstream(self, message):
        self.git("-C", str(self.upstream), "add", "-A")
        self.git(
            "-C",
            str(self.upstream),
            "-c",
            "user.name=Test",
            "-c",
            "user.email=test@example.com",
            "commit",
            "-m",
            message,
        )
        return self.git("-C", str(self.upstream), "rev-parse", "HEAD").stdout.strip()

    def run_script(self, *args, repo_url=None, expect_ok=True):
        env = dict(
            os.environ,
            SECURITY_AUDIT_SKILL_REPO=str(self.upstream if repo_url is None else repo_url),
        )
        result = subprocess.run(
            ["bash", str(self.script), *args],
            cwd="/",
            env=env,
            capture_output=True,
            text=True,
        )
        if expect_ok:
            self.assertEqual(result.returncode, 0, result.stderr)
        return result

    def test_syncs_skill_resolves_links_copies_license_and_links_claude(self):
        result = self.run_script()
        self.assertIn(self.v2_sha, result.stdout)

        dest = self.repo / ".agents/skills/security-audit"
        self.assertEqual((dest / "SKILL.md").read_text(), "---\nname: security-audit\n---\nv2\n")
        self.assertEqual((dest / "LICENSE").read_text(), "MIT License\n")
        self.assertEqual((dest / "validate.cjs").stat().st_mode & 0o777, 0o755)

        linked = dest / "nested/linked.txt"
        self.assertFalse(linked.is_symlink())
        self.assertEqual(linked.read_text(), "resolved content\n")

        claude_link = self.repo / ".claude/skills/security-audit"
        self.assertTrue(claude_link.is_symlink())
        self.assertEqual(os.readlink(claude_link), "../../.agents/skills/security-audit")
        self.assertEqual(claude_link.resolve(), dest.resolve())

        self.assertEqual([p.name for p in (self.repo / ".agents/skills").iterdir()], ["security-audit"])

    def test_resync_removes_stale_files_and_replaces_existing_claude_dir(self):
        # Start at v1, which includes obsolete.md.
        self.run_script("v1.0.0")
        dest = self.repo / ".agents/skills/security-audit"
        self.assertTrue((dest / "obsolete.md").is_file())

        # Replace the Claude symlink with a real directory to ensure resync fixes it.
        claude_link = self.repo / ".claude/skills/security-audit"
        claude_link.unlink()
        claude_link.mkdir(parents=True)
        (claude_link / "stale.txt").write_text("old")

        # Sync latest (v2), which removed obsolete.md.
        self.run_script()
        self.assertFalse((dest / "obsolete.md").exists())
        self.assertIn("v2", (dest / "SKILL.md").read_text())
        self.assertTrue(claude_link.is_symlink())
        self.assertEqual(os.readlink(claude_link), "../../.agents/skills/security-audit")

    def test_syncs_tag_full_sha_and_short_sha(self):
        dest = self.repo / ".agents/skills/security-audit"

        self.run_script("v1.0.0")
        self.assertIn("v1", (dest / "SKILL.md").read_text())

        self.run_script(self.v2_sha)
        self.assertIn("v2", (dest / "SKILL.md").read_text())

        self.run_script(self.v1_sha[:7])
        self.assertIn("v1", (dest / "SKILL.md").read_text())

    def test_failed_sync_preserves_existing_skill(self):
        self.run_script("v1.0.0")
        dest = self.repo / ".agents/skills/security-audit"

        # Invalid ref should fail without touching the existing synced copy.
        bad_ref = self.run_script("does-not-exist", expect_ok=False)
        self.assertNotEqual(bad_ref.returncode, 0)
        self.assertIn("v1", (dest / "SKILL.md").read_text())
        self.assertEqual([p.name for p in (self.repo / ".agents/skills").iterdir()], ["security-audit"])

        # Repo missing skills/security-audit/SKILL.md should also preserve existing copy.
        empty_upstream = self.root / "empty-upstream"
        self.git("init", "-b", "main", str(empty_upstream))
        (empty_upstream / "README.md").write_text("no skill here\n")
        self.git("-C", str(empty_upstream), "add", "-A")
        self.git(
            "-C",
            str(empty_upstream),
            "-c",
            "user.name=Test",
            "-c",
            "user.email=test@example.com",
            "commit",
            "-m",
            "Empty",
        )
        missing_skill = self.run_script(repo_url=empty_upstream, expect_ok=False)
        self.assertNotEqual(missing_skill.returncode, 0)
        self.assertIn("SKILL.md not found", missing_skill.stderr)
        self.assertIn("v1", (dest / "SKILL.md").read_text())

    def test_help_and_invalid_option(self):
        help_result = self.run_script("--help")
        self.assertIn("Usage:", help_result.stdout)

        bad_opt = self.run_script("--unknown", expect_ok=False)
        self.assertNotEqual(bad_opt.returncode, 0)
        self.assertIn("unknown option", bad_opt.stderr)
