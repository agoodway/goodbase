import json
import tempfile
import unittest
from pathlib import Path

import validate


class ContractTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        example = json.loads(Path(__file__).with_name("example.json").read_text())
        self.rows = {p: dict(example, profile=p, routes=["GET:/sample:list"])
                     for p in validate.PROFILES}
        self.write("baseline", dict.fromkeys(validate.SCENARIOS, self.rows))
        for name in validate.SCENARIOS:
            self.write(name, self.rows)

    def write(self, name, data):
        (self.root / (name + ".json")).write_text(json.dumps(data))

    def test_compare(self):
        validate.compare("sample", self.root)
        for field in ("routes", "selected_keys"):
            with self.subTest(field=field), self.assertRaises(ValueError):
                self.write("fresh", dict(self.rows, minimal={**self.rows["minimal"], field: []}))
                validate.compare("sample", self.root)

    def test_invalid(self):
        for patch in [dict(profile="expanded"), dict(assertions={}), dict(extra=True),
                      dict(hooks=["z", "a"]), dict(routes=["a", "a"]),
                      dict(assertions={"nested": []}), dict(suffix="other")]:
            with self.subTest(patch=patch), self.assertRaises(ValueError):
                self.write("fresh", dict(self.rows, minimal={**self.rows["minimal"], **patch}))
                validate.compare("sample", self.root)
        del self.rows["minimal"]
        self.write("fresh", self.rows)
        with self.assertRaises(ValueError):
            validate.compare("sample", self.root)

    def test_duplicate(self):
        (self.root / "fresh.json").write_text('{"minimal":{},' + json.dumps(self.rows)[1:])
        with self.assertRaises(ValueError):
            validate.compare("sample", self.root)


if __name__ == "__main__":
    unittest.main()
