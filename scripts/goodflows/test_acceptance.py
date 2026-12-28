"""GOODFLOWS=/path/to/goodflows python3 -B scripts/goodflows/test_acceptance.py -v

Python 3.11+. Run Fixtures alone without a checkout config. Repository reads the
base config but never executes checkout commands. Neither test suite uploads data.
"""

import os
from pathlib import Path
import re
import shutil
import socket
import subprocess
import tempfile
import time
import tomllib
import unittest

from compare_summaries import compare


ROOT = Path(__file__).resolve().parents[2]
CLI = Path(shutil.which(os.environ.get("GOODFLOWS", "goodflows")) or "goodflows").resolve()
STRICT = ["--reject-overrides", "--require-complete"]

# Baseline: rust-sdk.yml, swift-sdk.yml, openapi.yml and sdk-release.yml gates.
# The release package command deliberately does not skip verification.
CARGO = {
    "fmt": "cargo fmt --all --check",
    "clippy": "cargo clippy --workspace --locked --all-targets -- -D warnings",
    "test": "cargo test --workspace --locked",
}
PACKAGE = "cargo package -p goodbase-client --locked"
CODEGEN = {
    "install": "bun install --frozen-lockfile",
    "codegen-test": "bun test ./packages/api-client/codegen",
    "generate": "bun run --cwd packages/api-client generate",
    "drift": "bash scripts/check_generated_client.sh",
}
QUALITY = {"typecheck": "bun run typecheck", "lint": "bun run lint"}
COMMANDS = {
    "contracts": {
        "fetch": "mix deps.get --only dev --check-locked",
        "snapshots": "bash scripts/check_openapi.sh",
    },
    "scripts": {"test-scripts": "(cd app && mix goodbase.openapi.export --scope plugin "
                                "--plugin nonexistent.plugin /dev/null) && just test-scripts"},
    "rust": {**CARGO, "package": PACKAGE + " --no-verify", "cli": "just cli check"},
    "gpui": CARGO,
    "typescript": CODEGEN,
    "packages": {"install": CODEGEN["install"], **QUALITY, "test": "bun run test"},
    "swift": {"test": "swift test"},
    "release-check": {
        **CODEGEN, **QUALITY, "packed": "bash scripts/test_sdk_packages.sh",
        "rust-test": CARGO["test"], "package": PACKAGE,
    },
}
BACKEND = "lock-preflight prepare snapshot analysis core web optional lock-clean".split()
LINUX = "backend contracts scripts rust gpui typescript packages".split()
UPSTREAM = ("goodbase,goodbase_web,goodbase_issues,goodbase_runtime,goodbase_support,"
            "goodbase_analytics,goodbase_webhooks,goodbase_realtime,goodbase_search")


class GoodFlows(unittest.TestCase):
    def setUp(self):
        self.directory = self.enterContext(tempfile.TemporaryDirectory())
        self.root = Path(self.directory)
        self.env = {"HOME": self.directory, "PATH": "/usr/bin:/bin", "TMPDIR": self.directory,
                    "GIT_CEILING_DIRECTORIES": str(self.root.parent)}
        self.config = self.root / "goodflows.toml"
        self.assertEqual(self.invoke("--version").strip(), "goodflows 0.20.0")

    def invoke(self, *args, code=0):
        result = subprocess.run([CLI, *args], cwd=self.root, env=self.env, text=True,
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=20)
        self.assertEqual(result.returncode, code, result.stdout)
        return result.stdout


class Repository(GoodFlows):
    def setUp(self):
        super().setUp()
        source = ROOT / "goodflows.toml"
        if not source.exists():
            source = ROOT / ".goodflows.toml"
        shutil.copyfile(source, self.config)
        (self.root / "crates/goodbase-gpui").mkdir(parents=True)
        self.workflows = tomllib.loads(self.config.read_text())["workflows"]

    def test_every_mandatory_job_is_declared_and_required(self):
        for name, expected in {**COMMANDS, "backend": BACKEND, "ci": LINUX}.items():
            with self.subTest(workflow=name):
                self.invoke("validate", name, *STRICT)
                workflow = self.workflows[name]
                self.assertCountEqual([j["name"] for j in workflow["jobs"]], expected)
                self.assertCountEqual(workflow["require_passed"], expected)
        for job in self.workflows["ci"]["jobs"]:
            self.assertEqual(job["workflow"], job["name"])

    def test_backend_jobs_are_not_placeholders(self):
        # GoodFlows checks that a command ran, not whether `true` does useful work.
        for job in self.workflows["backend"]["jobs"]:
            with self.subTest(job=job["name"]):
                commands = [s["command"] for s in job.get("steps", [job])]
                self.assertTrue(any(not re.fullmatch(r"(?:true|:|exit 0|echo .*|#.*);?", c.strip())
                                    for c in commands), commands)

    def test_check_commands(self):
        for name, expected in COMMANDS.items():
            for job in self.workflows[name]["jobs"]:
                with self.subTest(workflow=name, job=job["name"]):
                    commands = [s["command"] for s in job.get("steps", [job])]
                    wanted = expected[job["name"]]
                    directory = {"gpui": "crates/goodbase-gpui", "swift": "sdks/swift"}.get(name)
                    if name == "contracts" and job["name"] == "fetch":
                        directory = "app"
                        if job.get("env", {}).get("GOODBASE_APPS") != UPSTREAM:
                            self.assertIn("GOODBASE_APPS=" + UPSTREAM, "\n".join(commands))
                    # Require an actual command, not a diagnostic echo or a swallowed failure.
                    prefix = r"(?:\w+=\S+\s+)*(?:exec\s+)?"
                    if directory and self.workflows[name].get("settings", {}).get("workdir") != directory:
                        prefix = rf"cd\s+(?:\./)?{directory}\s*(?:&&|\n)\s*" + prefix
                    self.assertTrue(any(re.fullmatch(prefix + re.escape(wanted), c.strip())
                                        for c in commands), f"expected {wanted!r}, found {commands}")


class Summaries(unittest.TestCase):
    def test_per_app_parity_not_just_grand_total(self):
        directory = Path(self.enterContext(tempfile.TemporaryDirectory()))
        serial, core, rest = (directory / file for file in ("serial", "core", "rest"))
        apps = sorted((ROOT / "app/apps").glob("*/mix.exs"))
        logs = [f"==> {app.parent.name}\n{i} tests, 0 failures (23 excluded)\n"
                for i, app in enumerate(apps, 1)]
        serial.write_text("".join(logs))
        core.write_text(logs[0])
        rest.write_text("".join(logs[1:]))
        compare(serial, [rest, core])
        with self.assertRaises(ValueError):
            compare(serial, [rest])
        with self.assertRaises(ValueError):
            compare(serial, [rest, core, core])
        core.write_text(logs[0].replace("1 tests", "2 tests"))
        rest.write_text(logs[1].replace("2 tests", "1 tests") + "".join(logs[2:]))
        with self.assertRaises(ValueError):
            compare(serial, [rest, core])


class Fixtures(GoodFlows):
    def gate(self, body='command = "touch ran"', *, required='"check"', extra=""):
        self.config.write_text(f'''[workflows.gate]
require_passed = [{required}]
[[workflows.gate.jobs]]
name = "check"
{body}
{extra}
''')

    def test_omitted_required_job(self):
        self.gate(required='"check", "forgotten"')
        self.assertIn("forgotten", self.invoke("run", "gate", *STRICT, code=2))
        self.assertFalse((self.root / "ran").exists())

    def test_partial_selection_refused(self):
        self.gate(required='"check", "second"', extra='''[[workflows.gate.jobs]]
name = "second"
command = "touch second"''')
        self.invoke("run", "gate", *STRICT, "--jobs", "check", code=2)
        self.assertFalse((self.root / "ran").exists())

    def test_all_steps_skipped_is_not_work(self):
        self.gate('steps = [{id="only", command="touch ran", condition="false"}]')
        self.invoke("run", "gate", *STRICT, code=1)
        self.assertFalse((self.root / "ran").exists())

    def test_skipped_descendant_fails_parent_even_with_other_work(self):
        self.gate('workflow = "child"', extra='''[workflows.child]
require_passed = ["ready", "leaf"]
[[workflows.child.jobs]]
name = "ready"
command = "touch ready"
[[workflows.child.jobs]]
name = "leaf"
depends_on = ["ready"]
condition = "false"
command = "touch ran"''')
        self.assertIn("skipped_condition", self.invoke("run", "gate", *STRICT, code=1))
        self.assertTrue((self.root / "ready").exists())
        self.assertFalse((self.root / "ran").exists())

    def test_missing_component_and_skipped_dependent(self):
        self.gate('condition = "test -d component"\ncommand = "touch ready"',
                  required='"check", "dependent"', extra='''[[workflows.gate.jobs]]
name = "dependent"
depends_on = ["check"]
command = "touch ran"''')
        self.assertIn("skipped_dependency", self.invoke("run", "gate", *STRICT, code=1))
        self.assertFalse((self.root / "ran").exists())
        (self.root / "component").mkdir()
        self.invoke("run", "gate", *STRICT)
        self.assertTrue((self.root / "ran").exists())

    def test_optional_skip_allowed(self):
        self.gate(extra='''[[workflows.gate.jobs]]
name = "extra"
condition = "false"
command = "exit 1"''')
        self.invoke("run", "gate", *STRICT)
        self.assertTrue((self.root / "ran").exists())

    def test_timeout(self):
        self.gate('timeout_secs = 1\ncommand = "touch started; exec sleep 10"')
        self.assertIn("timed_out", self.invoke("run", "gate", *STRICT, code=1))
        self.assertTrue((self.root / "started").exists())

    def test_sigterm(self):
        self.gate('command = "touch started; exec sleep 10"')
        with subprocess.Popen([CLI, "run", "gate", *STRICT], cwd=self.root, env=self.env,
                              stdout=subprocess.PIPE, stderr=subprocess.STDOUT) as child:
            deadline = time.monotonic() + 5
            while not (self.root / "started").exists() and time.monotonic() < deadline:
                time.sleep(0.02)
            child.terminate()
            output, _ = child.communicate(timeout=8)
            self.assertTrue((self.root / "started").exists(), output)
            self.assertEqual(child.returncode, 143, output)

    def test_overrides_refused_before_work(self):
        self.gate()
        for layer in ("repo", "local"):
            with self.subTest(layer=layer):
                override = self.root / f"goodflows.{layer}.toml"
                override.write_text("[settings]\nparallelism = 1\n")
                self.assertIn("overrides_rejected", self.invoke("run", "gate", *STRICT,
                                                             "--json", code=2))
                override.unlink()
                self.assertFalse((self.root / "ran").exists())

    def test_required_reporting_missing_then_unreachable(self):
        self.gate(extra='[reporting]\nproject = "fixture"\nhistory = true')
        args = ("run", "gate", *STRICT, "--require-reporting", "--json")
        self.assertIn("reporting_unavailable", self.invoke(*args, code=2))
        self.assertFalse((self.root / "ran").exists())
        # Hold the port without listening: connection refused, never an external upload.
        with socket.socket() as sock:
            sock.bind(("127.0.0.1", 0))
            self.env.update(GOODFLOWS_URL=f"http://127.0.0.1:{sock.getsockname()[1]}",
                            GOODFLOWS_API_KEY="fixture")
            self.invoke(*args, code=1)
            self.assertTrue((self.root / "ran").exists())


if __name__ == "__main__":
    unittest.main()
