"""Tests for check_versions.py: what it reports and what --write rewrites."""
# Usage: python3 script/docs/test_check_versions.py
import os
import sys
import unittest

sys.path.insert(0, os.path.dirname(__file__))
import check_versions as versions  # noqa: E402

PAGE = """```yaml
dependencies:
  cql:
    github: azutoolkit/cql
    version: {pin}
  mysql:
    github: crystal-lang/crystal-mysql
    version: ~> 0.16.0
```
"""


def problems(text, version="1.2.1", crystal="1.19.1"):
    """Return the messages for *text* as page.md, without the location."""
    return [problem.split(": ", 1)[1] for problem in versions.problems("page.md", text, version, crystal)]


class CheckVersionsTest(unittest.TestCase):

    """One case per rule."""

    def test_manifest(self):
        self.assertEqual(versions.manifest("name: cql\nversion: 1.2.1\ncrystal: '>= 1.19.1'\n"), ("1.2.1", "1.19.1"))
        self.assertEqual(versions.manifest("name: cql\nversion: 1.2.1\ncrystal: 1.19.1\n"), ("1.2.1", None))
        with self.assertRaises(SystemExit):
            versions.manifest("name: cql\n")

    def test_current_pin_passes_and_other_shards_are_left_alone(self):
        self.assertEqual(problems(PAGE.format(pin="~> 1.2")), [])

    def test_old_pin_is_reported_at_its_line(self):
        found = versions.problems("page.md", PAGE.format(pin="~> 1.1"), "1.2.1", "1.19.1")
        self.assertEqual(len(found), 1)
        self.assertTrue(found[0].startswith("page.md:5: cql is pinned `~> 1.1`"))

    def test_pre_v1_versions_and_words(self):
        self.assertEqual(len(problems(PAGE.format(pin="~> 0.0.808"))), 2)  # the pin and the 0.0.N version
        self.assertEqual(len(problems("CQL is pre-1.0 (`0.0.x`).")), 1)
        self.assertEqual(problems("connect to 127.0.0.1 or 10.0.0.5, timeout 0.05"), [])

    def test_crystal_floor(self):
        self.assertEqual(problems("CQL needs Crystal 1.19.1 or later."), [])
        self.assertEqual(len(problems("CQL needs Crystal 1.16.0 or later.")), 1)
        self.assertEqual(len(problems("[![Crystal ≥ 1.16.0](https://img.shields.io/badge/crystal-%E2%89%A5%201.16.0-0)]")), 2)
        self.assertEqual(problems("CI builds with Crystal 1.22.1."), [])

    def test_write_moves_only_the_cql_pin(self):
        written = versions.with_pins(PAGE.format(pin="~> 1.2"), "1.3.0")
        self.assertIn("version: ~> 1.3\n", written)
        self.assertIn("version: ~> 0.16.0", written)
        self.assertEqual(problems(written, version="1.3.0"), [])
        self.assertEqual(versions.with_pins(written, "1.3.4"), written)

    def test_write_keeps_what_follows_the_pin(self):
        for tail in ("\n\n  mysql:\n", "", "\r\n```\r\n", "  # the ORM\n"):
            with self.subTest(tail=tail):
                text = "  cql:\n    github: azutoolkit/cql\n    version: ~> 1.1" + tail
                self.assertEqual(versions.with_pins(text, "1.2.1"), text.replace("~> 1.1", "~> 1.2"))

    def test_a_quoted_pin_is_the_same_pin(self):
        self.assertEqual(problems(PAGE.format(pin="'~> 1.2'")), [])

    def test_a_wrapped_crystal_floor_is_read(self):
        self.assertEqual(len(problems("CQL needs Crystal 1.16.0 or\nlater.")), 1)


if __name__ == "__main__":
    unittest.main()
