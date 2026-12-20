import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import tomllib
import unittest


class McpSetupTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.home = Path(tmp.name)
        self.main = self.home / "main tree"
        self.tree = self.home / "linked tree"
        self.env = dict(PATH=os.environ["PATH"], HOME=str(self.home), GIT_CONFIG_NOSYSTEM="1")
        self.main.mkdir()
        self.git("init", "-b", "main")
        repo = Path(__file__).resolve().parents[2]
        shutil.copytree(repo / "app/scripts", self.main / "app/scripts")
        shutil.copy(repo / ".gitignore", self.main)
        self.git("add", ".")
        self.git("-c", "user.name=Fixture", "-c", "user.email=test@example.org",
                 "commit", "-m", "fixture")
        self.git("worktree", "add", "-q", "-b", "feature", str(self.tree))
        (self.tree / "app/.env.dev.local").write_text("PORT=4222\n")
        self.amp = self.main / ".amp/settings.json"
        self.codex = self.main / ".codex/config.toml"

    def git(self, *args):
        return subprocess.check_output(["git", *args], cwd=self.main, env=self.env)

    def setup_mcp(self, *args, tree=None, fails=False, **env):
        result = subprocess.run(["python3", "-I", "app/scripts/setup_mcp.py", *args],
                                cwd=tree or self.main, env=self.env | env,
                                text=True, capture_output=True)
        self.assertEqual(result.returncode == 0, not fails, result.stderr)
        return result.stdout

    def test_explicit_opt_in_and_dry_run(self):
        self.setup_mcp("--codex", fails=True)
        self.setup_mcp("--tidewave", fails=True)
        self.setup_mcp("--from-env")
        self.assertIn("127.0.0.1:4000", self.setup_mcp("--codex", "--tidewave", "--dry-run"))
        self.assertFalse(self.codex.parent.exists())
        self.assertFalse(self.amp.parent.exists())

    def test_workie_uses_assigned_port_only_for_selected_client(self):
        self.setup_mcp("--from-env", tree=self.tree, GOODBASE_TIDEWAVE_CLIENTS="amp")
        settings = json.loads((self.tree / ".amp/settings.json").read_text())
        self.assertEqual(settings["amp.mcpServers"]["tidewave"],
                         {"url": "http://127.0.0.1:4222/tidewave/mcp"})
        self.assertFalse((self.tree / ".codex").exists())

    def test_precedence_and_no_execution(self):
        for i, name in enumerate([".env", ".env.local", ".env.dev", ".env.dev.local"]):
            (self.main / "app" / name).write_text(
                f'SECRET=$(touch unexpected)\nexport PORT = "500{i}" # comment\n')
            self.assertIn(f":500{i}/", self.setup_mcp("--amp", "--tidewave", "--dry-run"))
        self.setup_mcp("--codex", "--tidewave", PORT="6178")
        self.assertIn(":6178/", self.codex.read_text())
        self.assertEqual(list(self.main.rglob("unexpected")), [])

    def test_invalid_or_conflicting_ports(self):
        for port in ["", "0", "65536", "4222", "04222", "$(touch unexpected)"]:
            self.setup_mcp("--codex", "--tidewave", PORT=port, fails=True)
        self.assertFalse(self.codex.exists())
        self.assertEqual(list(self.main.rglob("unexpected")), [])

    def test_shell_override_cannot_reuse_a_saved_sibling_target(self):
        self.setup_mcp("--amp", "--tidewave", tree=self.tree, PORT="6111")
        self.setup_mcp("--codex", "--tidewave", PORT="6111", fails=True)
        self.assertFalse(self.codex.exists())

    def test_repeat_preserves_unrelated_servers_and_ignores_files(self):
        self.amp.parent.mkdir()
        self.codex.parent.mkdir()
        original = '# comment\n[mcp_servers.other]\ncommand = "example"\n'
        self.codex.write_text(original)
        self.amp.write_text('{"amp.mcpServers":{"other":{"command":"example"}}}')
        args = ["--codex", "--amp", "--tidewave"]
        self.setup_mcp(*args)
        self.assertTrue(self.codex.read_text().startswith(original))
        self.assertEqual(json.loads(self.amp.read_text())["amp.mcpServers"]["other"],
                         {"command": "example"})
        self.assertEqual(self.git("status", "--porcelain"), b"")
        before = [path.read_bytes() for path in (self.amp, self.codex)]
        self.setup_mcp(*args)
        self.assertEqual([path.read_bytes() for path in (self.amp, self.codex)], before)

    def test_malformed_or_conflicting_config_aborts_both(self):
        self.amp.parent.mkdir()
        for invalid in ['{', '{"a":1,"a":2}', '{"amp.mcpServers":[]}',
                        '{"amp.mcpServers":{"goodbase_tidewave":{"url":"custom"}}}']:
            self.amp.write_text(invalid)
            self.setup_mcp("--codex", "--amp", "--tidewave", fails=True)
            self.assertEqual(self.amp.read_text(), invalid)
            self.assertFalse(self.codex.exists())
        self.codex.parent.mkdir()
        self.codex.write_text("bad =")
        self.setup_mcp("--codex", "--tidewave", fails=True)
        self.assertEqual(self.codex.read_text(), "bad =")

    def test_refuses_symlinks_and_tracked_config(self):
        self.codex.parent.symlink_to(self.home)
        self.setup_mcp("--codex", "--tidewave", fails=True)
        self.assertFalse((self.home / "config.toml").exists())
        self.amp.parent.mkdir()
        self.amp.symlink_to(self.home / "external")
        self.setup_mcp("--amp", "--tidewave", fails=True)
        self.amp.unlink()
        self.amp.write_text("{}")
        self.git("add", "-f", ".amp/settings.json")
        self.setup_mcp("--amp", "--tidewave", fails=True)
        self.assertEqual(self.amp.read_text(), "{}")

    def test_runtime_alone_pins_physical_tree_and_refuses_stale_entry(self):
        binary = self.home / "fixture binary"
        args = ["--codex", "--runtime", str(binary)]
        self.setup_mcp(*args, tree=self.tree, fails=True)
        binary.write_text("#!/bin/sh\ntouch unexpected\n")
        binary.chmod(0o700)
        self.setup_mcp(*args, tree=self.tree)
        config = tomllib.loads((self.tree / ".codex/config.toml").read_text())
        self.assertEqual(config["mcp_servers"], {"goodbase_runtime": {
            "command": str(binary), "args": ["runtime", "mcp", "--worktree", str(self.tree)]}})
        self.assertEqual(list(self.home.rglob("unexpected")), [])
        moved = self.home / "moved tree"
        self.git("worktree", "move", str(self.tree), str(moved))
        self.setup_mcp(*args, tree=moved, fails=True)

    def test_all_clients_both_transports_and_port_refresh(self):
        binary = self.home / "cli binary"
        binary.write_text("#!/bin/sh\ntouch unexpected\n")
        binary.chmod(0o700)
        args = ["--all", "--runtime", str(binary), "--tidewave"]
        targets = [
            (".codex/config.toml", "mcp_servers", "tidewave", "url"),
            (".grok/config.toml", "mcp_servers", "tidewave", "url"),
            (".amp/settings.json", "amp.mcpServers", "tidewave", "url"),
            (".mcp.json", "mcpServers", "tidewave-worktree", "url"),
            (".agents/mcp_config.json", "mcpServers", "tidewave-worktree", "serverUrl"),
        ]
        self.setup_mcp(*args, "--dry-run")
        for name, *_ in targets:
            self.assertFalse((self.main / name).exists())
        self.setup_mcp(*args)
        self.setup_mcp(*args, PORT="5111")
        for name, key, alias, field in targets:
            text = (self.main / name).read_text()
            config = tomllib.loads(text) if name.endswith(".toml") else json.loads(text)
            servers = config[key]
            self.assertEqual(set(servers), {alias, "goodbase_runtime"})
            self.assertEqual(servers[alias][field], "http://127.0.0.1:5111/tidewave/mcp")
            runtime = servers["goodbase_runtime"]
            self.assertEqual(runtime["command"], str(binary))
            self.assertEqual(runtime["args"], ["runtime", "mcp", "--worktree", str(self.main)])
            if name == ".mcp.json":
                self.assertEqual(runtime["type"], "stdio")
                self.assertEqual(servers[alias]["type"], "http")
        self.assertEqual(self.setup_mcp(*args, PORT="5111").count("Unchanged"), 5)
        self.assertEqual(self.git("status", "--porcelain"), b"")
        self.assertFalse((self.main / "unexpected").exists())

    def test_refresh_reuses_legacy_entries_and_preserves_custom_settings(self):
        self.codex.parent.mkdir()
        original = ('[mcp_servers.goodbase_tidewave]\n'
                    'url = "http://127.0.0.1:4000/tidewave/mcp" # keep\n'
                    'enabled = false\n')
        self.codex.write_text(original)
        agent = self.main / ".agents/mcp_config.json"
        agent.parent.mkdir()
        server = {"serverUrl": "http://127.0.0.1:4000/tidewave/mcp",
                  "disabled": True, "headers": {"X-Test": "1"}}
        agent.write_text(json.dumps({"mcpServers": {"tidewave-worktree": server}}))
        self.setup_mcp("--from-env", GOODBASE_TIDEWAVE_CLIENTS="codex,antigravity", PORT="5111")
        self.assertEqual(self.codex.read_text(), original.replace("4000", "5111"))
        server["serverUrl"] = "http://127.0.0.1:5111/tidewave/mcp"
        self.assertEqual(json.loads(agent.read_text()), {"mcpServers": {"tidewave-worktree": server}})
        self.assertFalse(self.amp.exists())

    def test_conflicts_in_last_client_abort_all_writes(self):
        agent = self.main / ".agents/mcp_config.json"
        agent.parent.mkdir()
        for servers in [{"tidewave-worktree": {"command": "my-proxy"}},
                        {"tidewave": {}, "goodbase_tidewave": {}},
                        {"tidewave-worktree": {"serverUrl": "https://other.example/mcp"}},
                        {"tidewave-worktree": None}]:
            original = json.dumps({"mcpServers": servers})
            agent.write_text(original)
            self.setup_mcp("--all", "--tidewave", fails=True)
            self.assertEqual(agent.read_text(), original)
            self.assertFalse(self.codex.exists())
            self.assertFalse((self.main / ".mcp.json").exists())

    def test_saved_sibling_targets_include_new_clients(self):
        self.setup_mcp("--claude", "--tidewave", tree=self.tree, PORT="6111")
        self.setup_mcp("--grok", "--tidewave", PORT="6111", fails=True)
        self.setup_mcp("--from-env", GOODBASE_TIDEWAVE_CLIENTS="amp,unknown", fails=True)
        self.assertFalse(self.amp.exists())
