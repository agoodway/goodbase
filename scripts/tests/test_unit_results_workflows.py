"""The tests workflow gb-setup installs keeps a commit's unit results under the
name docs/operations/deployment.md downloads, in the file `just deploy` reads."""

from pathlib import Path
import re
import unittest


ROOT = Path(__file__).resolve().parents[2]
TESTS = (ROOT / ".agents/skills/gb-setup/assets/tests.yml").read_text()
DOCS = (ROOT / "docs/operations/deployment.md").read_text()


def step(name):
    """The `with` and `env` lines of the workflow step called `name`."""
    lines = TESTS.splitlines()
    start = next(i for i, line in enumerate(lines) if line.strip() == f"- name: {name}")
    indent = len(lines[start]) - len(lines[start].lstrip())
    body = []
    for line in lines[start + 1 :]:
        if line.strip() and len(line) - len(line.lstrip()) <= indent:
            break
        body.append(line)
    return body


def value(body, key):
    return next(line.split(":", 1)[1].strip() for line in body if line.strip().startswith(key + ":"))


class UnitResultsWorkflowsTest(unittest.TestCase):
    def test_one_full_run_is_uploaded_under_the_name_the_docs_download(self):
        run = step("Run every test and record this commit's unit results")
        upload = step("Keep the full run for this commit's deploy")
        self.assertEqual(value(run, "run"), "mix test")
        self.assertEqual(value(run, "GOODBASE_TEST_COMMIT"), "${{ github.sha }}")
        self.assertEqual(value(upload, "path"), value(run, "GOODBASE_TEST_RESULTS") + "/${{ github.sha }}.json")
        self.assertEqual(value(upload, "name"), "unit-results-${{ github.sha }}")
        self.assertIn('gh run download --name "unit-results-$(git rev-parse HEAD)"', DOCS)
        self.assertNotRegex(TESTS, re.compile(r"--partitions|MIX_TEST_PARTITION|--only|--max-failures"))


if __name__ == "__main__":
    unittest.main()
