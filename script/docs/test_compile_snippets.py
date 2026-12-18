"""Tests for compile_snippets.py: what a page compiles, its markers and the compile-fail gate."""
# Usage: python3 script/docs/test_compile_snippets.py   (needs no compiler)
import os
import sys
import tempfile
import types
import unittest

sys.path.insert(0, os.path.dirname(__file__))
import compile_snippets as snippets  # noqa: E402

PAGE = """Intro.

<!-- docs-check: compile-fail -->
```crystal
User.where { nmae == "Ada" }  # misspelled column

User.where { age == "x" }     # a String compared with an Int32 column
```

```text
Error: undefined local variable or method 'nmae' for User::Columns (with ... yield)
Error: CQL: cannot compare a Int32 column with String
```

<!-- docs-check: compile-fail -->
```crystal
# a comment line is not checked
User.joins(:post) # ... to match a member of enum User::Association. Did you mean :posts?
```
"""


def result(code, output):
    """Return what subprocess.run would for a compiler that exited *code* printing *output*."""
    return types.SimpleNamespace(returncode=code, stdout="", stderr=output)


class CompileFailTest(unittest.TestCase):

    """The gate's own rules, without running the compiler."""

    def setUp(self):
        handle, self.page = tempfile.mkstemp(suffix=".md")
        with os.fdopen(handle, "w", encoding="utf-8") as out:
            out.write(PAGE)
        self.addCleanup(os.remove, self.page)
        self.jobs = snippets.page_jobs(self.page)

    def test_one_check_per_code_line(self):
        self.assertEqual([job[0].label.split(":")[-1] for job in self.jobs],
                         ["5 must not compile", "7 must not compile", "18 must not compile"])

    def test_messages_come_from_the_text_block_or_the_comment(self):
        self.assertEqual(self.jobs[0][0].refusal,
                         ["undefined local variable or method 'nmae' for User::Columns (with", "yield)"])
        self.assertEqual(self.jobs[2][0].refusal,
                         ["to match a member of enum User::Association. Did you mean :posts?"])

    def test_the_line_is_compiled_after_the_prelude(self):
        source = self.jobs[1][0].files["main.cr"].text
        self.assertTrue(source.startswith(snippets.PRELUDE))
        self.assertTrue(source.rstrip().endswith('User.where { age == "x" }'))
        self.assertNotIn("nmae", source)

    def test_a_line_that_compiles_fails(self):
        status, message = snippets.refused(self.jobs[0][0], result(0, ""))
        self.assertEqual(status, "FAIL")
        self.assertIn("it compiles", message)

    def test_another_error_fails(self):
        status, message = snippets.refused(self.jobs[1][0], result(1, "Error: unexpected token"))
        self.assertEqual(status, "FAIL")
        self.assertIn("does not say", message)

    def test_the_quoted_message_passes_across_line_breaks(self):
        output = "Error: expected argument #1 to 'User.joins' to match a member of enum User::Association.\n\nDid you mean :posts?"
        self.assertEqual(snippets.refused(self.jobs[2][0], result(1, output))[0], "OK")

    def test_pieces_must_come_in_order(self):
        output = "yield) undefined local variable or method 'nmae' for User::Columns (with"
        self.assertEqual(snippets.refused(self.jobs[0][0], result(1, output))[0], "FAIL")

    def test_a_line_without_a_message_fails(self):
        check = snippets.compile_check("x", "main.cr", {})
        check.refusal = []
        self.assertEqual(snippets.refused(check, result(1, "Error: anything"))[0], "FAIL")


COVERAGE = """<!-- docs-check: setup
AppDB.table :orders do
  primary :id, Int64
end
-->

```crystal
require "cql"
require "./schema"
Order.count
```

<!-- docs-check: in="class User" -->
```crystal
validate :name, presence: true
```

Prose cancels a marker.

<!-- docs-check: skip -->
```crystal
skipped_without_a_reason
```

<!-- docs-check: skip reason="needs a Redis server" -->
```crystal
CQL::Cache::RedisCache.new("redis://localhost")
```

<!-- docs-check: no-such-marker -->
```crystal
1
```

<!-- docs-check: new-program -->
```crystal
class User
  include CQL::ActiveRecord::Model(Int64)
end
Post.count
```
"""


class CoverageTest(unittest.TestCase):

    """Every crystal block is compiled, or skipped with a reason; nothing is left out silently."""

    def setUp(self):
        handle, self.page = tempfile.mkstemp(suffix=".md")
        with os.fdopen(handle, "w", encoding="utf-8") as out:
            out.write(COVERAGE)
        self.addCleanup(os.remove, self.page)
        self.jobs = [job[0] for job in snippets.page_jobs(self.page)]
        self.programs = [check for check in self.jobs if check.parts]
        self.verdicts = [check.verdict for check in self.jobs if check.verdict]

    def test_hidden_setup_is_part_of_the_program_the_next_block_starts(self):
        self.assertEqual([[part.marker for part in check.parts] for check in self.programs],
                         [["setup", None, None], ["new-program"]])
        self.assertIn("AppDB.table :orders do", self.programs[0].files["main.cr"].text)

    def test_setup_lines_are_located_in_the_page(self):
        source = self.programs[0].files["main.cr"]
        line = source.text.split("\n").index("AppDB.table :orders do") + 1
        self.assertEqual(source.locate(line), (self.page, 2))

    def test_a_relative_require_is_dropped(self):
        text = self.programs[0].files["main.cr"].text
        self.assertNotIn('require "./schema"', text)
        self.assertIn("Order.count", text)

    def test_a_class_body_fragment_is_wrapped(self):
        self.assertIn("class User\nvalidate :name, presence: true\nend\n", self.programs[0].files["main.cr"].text)

    def test_a_skip_needs_a_reason(self):
        statuses = [status for status, _ in self.verdicts]
        self.assertEqual(statuses, ["FAIL", "SKIP", "FAIL"])
        self.assertIn("a skip needs a reason", self.verdicts[0][1])
        self.assertIn("(needs a Redis server)", self.verdicts[1][1])
        self.assertIn("unknown marker", self.verdicts[2][1])

    def test_the_prelude_leaves_out_a_model_the_page_defines(self):
        text = self.programs[1].files["main.cr"].text
        self.assertEqual(text.count("class User\n"), 1)
        self.assertIn("db_context AppDB, :posts", text)
        self.assertNotIn("class Comment", text)

    def test_a_program_without_the_shared_names_gets_only_the_require(self):
        source = snippets.program([snippets.Block(self.page, "crystal", None, 1, "CQL::Schema", None)])
        self.assertEqual(source.text, 'require "cql"\nCQL::Schema\n')


MID_PAGE = """```crystal
require "cql"
first = 1
```

<!-- docs-check: setup
hidden = 2
-->

<!-- docs-check: new-program in="class User" -->
```crystal
validate :name, bogus: hidden
```
"""


class ProgramTest(unittest.TestCase):

    """A page program: where a setup goes, and how a failing block is found and left out."""

    def setUp(self):
        handle, self.page = tempfile.mkstemp(suffix=".md")
        with os.fdopen(handle, "w", encoding="utf-8") as out:
            out.write(MID_PAGE)
        self.addCleanup(os.remove, self.page)
        self.programs = [job[0] for job in snippets.page_jobs(self.page)]

    def test_a_setup_before_a_starting_block_goes_with_it(self):
        self.assertEqual([[part.marker for part in check.parts] for check in self.programs],
                         [[None], ["setup", "new-program"]])

    def test_an_error_on_the_wrapper_line_is_the_blocks(self):
        source = self.programs[1].files["main.cr"]
        opener = source.text.split("\n").index("validate :name, bogus: hidden")  # the line before it
        self.assertEqual(source.locate(opener), (self.page, 12))
        self.assertEqual(source.locate(opener + 2), (self.page, 12))

    def test_a_failing_block_is_reported_and_the_rest_compiled_again(self):
        compiled = []

        def fake(check, _project):
            text = check.files["main.cr"].text
            compiled.append(text)
            if "bogus" in text:
                line = text.split("\n").index("validate :name, bogus: hidden")  # the wrapper's opener
                return result(1, f"In main.cr:{line}:3\n\nError: no such option")
            return result(0, "")

        original, snippets.execute = snippets.execute, fake
        self.addCleanup(setattr, snippets, "execute", original)
        results = snippets.perform_program(self.programs[1].parts, "/nowhere", "/no-lib", [])
        self.assertEqual([(status, size) for status, _, size in results], [("FAIL", 1), ("OK", 0)])
        self.assertIn(f"{self.page}:12", results[0][1])
        self.assertEqual(len(compiled), 2)
        self.assertNotIn("bogus", compiled[1])

    def test_an_error_nowhere_in_the_page_fails_the_whole_program(self):
        original, snippets.execute = snippets.execute, lambda check, _project: result(1, "Error: in lib")
        self.addCleanup(setattr, snippets, "execute", original)
        results = snippets.perform_program(self.programs[0].parts, "/nowhere", "/no-lib", [])
        self.assertEqual([(status, size) for status, _, size in results], [("FAIL", 1)])

    def test_an_unclosed_setup_stops_the_run(self):
        with open(self.page, "w", encoding="utf-8") as out:
            out.write("<!-- docs-check: setup\nx = 1\n\n```crystal\nx\n```\n<!-- docs-check: new-program -->\n")
        with self.assertRaises(SystemExit):
            snippets.blocks(self.page)


TUTORIAL = """{% code title="src/app.cr" %}
```crystal
require "cql"
```
{% endcode %}

```crystal
first = 1
```

```crystal
second = first
```
"""


class TutorialFragmentTest(unittest.TestCase):

    """An untitled block of a tutorial is compiled after the project's entry file and the page's earlier fragments."""

    def setUp(self):
        directory = tempfile.mkdtemp()
        self.addCleanup(lambda: __import__("shutil").rmtree(directory))
        self.page = os.path.join(directory, "page.md")
        with open(self.page, "w", encoding="utf-8") as out:
            out.write(TUTORIAL)
        self.checks = snippets.tutorial_job([self.page])

    def test_each_fragment_is_a_check(self):
        self.assertEqual([check.label.split(":")[-1] for check in self.checks], ["8", "12"])
        self.assertEqual([check.entry for check in self.checks], ["src/app.cr", "src/app.cr"])
        self.assertEqual([len(check.parts) for check in self.checks], [1, 2])

    def test_a_setup_nothing_follows_fails(self):
        with open(self.page, "a", encoding="utf-8") as out:
            out.write("\n<!-- docs-check: setup\nnever = 1\n-->\n")
        self.assertEqual(snippets.tutorial_job([self.page])[-1].verdict[0], "FAIL")

    def test_a_failed_fragment_is_left_out_of_the_next(self):
        failed, compiled = set(), []

        def fake(check, _project):
            compiled.append(check.files["docs_check_fragment.cr"].text)
            return result(1 if len(compiled) == 1 else 0, "Error: boom")

        original, snippets.execute = snippets.execute, fake
        self.addCleanup(setattr, snippets, "execute", original)
        statuses = [snippets.perform_fragment(check, "/nowhere", failed)[0] for check in self.checks]
        self.assertEqual(statuses, ["FAIL", "OK"])
        self.assertEqual(compiled[1], 'require "./src/app.cr"\nsecond = first\n')


if __name__ == "__main__":
    unittest.main()
