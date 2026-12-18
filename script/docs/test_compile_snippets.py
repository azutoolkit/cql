"""Tests for the compile-fail gate of compile_snippets.py: which lines it checks and when it accepts a refusal."""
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


if __name__ == "__main__":
    unittest.main()
