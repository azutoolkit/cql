"""Compile every Crystal example in the docs, so a page cannot drift from the API."""
# Each program is built with `crystal build --no-codegen`: a renamed method or a wrong argument in a page fails CI
# instead of a reader's build. Every crystal block is compiled, must not compile, or is skipped with a reason.
#
# What is compiled:
# - Tutorials: each titled block ({% code title="src/x.cr" %}) is written to a scratch project in page order, and each
#   `crystal src/x.cr` or `crystal run src/x.cr` command a page shows compiles that program as it stands at that point.
#   Pages named NN-*.md in one directory form one project; any other tutorial page is a project of its own.
#   An untitled crystal block is compiled alone, in a file that requires the project's entry file at that point.
# - Other pages: the crystal blocks of a page form one program, in page order. A block that requires "cql" and no
#   relative file starts a new program (a page that shows whole alternatives). A `require "./x"` line is dropped: the
#   file it names is an earlier block. A program that uses `AppDB`, `User`, `Post`, `Comment` or `Profile` without
#   defining `AppDB` gets the prelude's schema and whichever of those models it does not define (see PRELUDE).
#   When a program fails, the failing block is left out and the rest compiled again, so one run reports every block.
#
# Markers, an HTML comment above a block (a line of prose in between cancels it):
# - `<!-- docs-check: setup` ... `-->`, over several lines, holds Crystal that is compiled where it stands and not
#   shown: the tables, models and variables the page's examples assume (`AppDB.table :orders do ... end`,
#   `user = User.find!(1)`). Right before a block that starts a program, it belongs to that program. In a tutorial it
#   goes before each later untitled block of the page.
# - `<!-- docs-check: in="class User" -->` compiles the block inside `class User` ... `end`, for a block that shows
#   only lines of a class body. Any opener that `end` closes works (`in="AppDB.table :posts do"`). It combines with
#   `new-program`.
# - `<!-- docs-check: skip reason="needs a running Redis" -->` leaves the block out. The reason is required.
# - `<!-- docs-check: new-program -->` starts a new program at the block, for a page that shows alternatives.
# - `<!-- docs-check: run -->` on a shell block in a tutorial runs its `crystal src/x.cr` commands instead of only
#   compiling them, and runs its other lines with bash, one line at a time, for a step whose output (a generated schema
#   file) a later step needs. Running needs SQLite; each command has 10 minutes.
# - `<!-- docs-check: compile-fail -->` on a crystal block outside the tutorials says that no line of it compiles.
#   Each line with code is added, alone, to the page's program so far (or the prelude) and must be refused by the
#   compiler with the message the page quotes: the line's trailing comment, or, when a `text` block follows with one
#   `Error: ` line per code line, that line (another number of them stops the run). `...` in a quoted message stands
#   for any text, and line breaks in the compiler's output count as spaces. A line that compiles, or fails with
#   another message, fails the check, so a documented compiler error cannot quietly stop happening.
# - `<!-- docs-check: compile-fail-block -->` says the block as a whole does not compile (an error that takes several
#   lines to show). The message is the `Error: ` lines of the `text` block after it, or the last trailing comment,
#   or what follows `Error: ` in the block's comment lines.
#
# A block that requires one of OPTIONAL_SHARDS when it is missing from lib/ is left out (reported, not failed); any
# other unresolved require fails. Compiler errors are reported at the Markdown page and line.
#
# A compiler warning fails a program too: a deprecated call is not an example of the current API.
#
# Usage: python3 script/docs/compile_snippets.py [-j JOBS] [PAGE.md ...]
#        (default: README.md and every page in docs/, examples/ and playground/)
#        (from the repository root, after `shards install`; CRYSTAL selects the compiler; exits 1 on any failure)
import argparse
import concurrent.futures
import os
import re
import shutil
import subprocess  # nosec B404 - runs the Crystal compiler and the docs' own commands
import sys
import tempfile
from dataclasses import dataclass, field, replace

ROOT = os.getcwd()
CRYSTAL = os.environ.get("CRYSTAL", "crystal")
FENCE_OPEN = re.compile(r"^(\s*)```+\s*([\w+-]*)")
FENCE_CLOSE = re.compile(r"^\s*```+\s*$")
CODE_TITLE = re.compile(r'\{%\s*code\s+title="([^"]+)"')
MARKER = re.compile(r"<!--\s*docs-check:\s*(.*?)\s*-->")
SETUP_OPEN = re.compile(r"^\s*<!--\s*docs-check:\s*setup\s*$")
ATTRIBUTE = re.compile(r'([\w-]+)="([^"]*)"')
MARKERS = {"skip", "new-program", "run", "compile-fail", "compile-fail-block", "setup"}
RELATIVE_REQUIRE = re.compile(r'^[ \t]*require\s+"\.{1,2}/[^"]*"[ \t]*(?:#.*)?$', re.M)
MAIN_LINE = re.compile(r"(?<![\w/.-])main\.cr:(\d+)")
RUN_COMMAND = re.compile(r"^\s*crystal\s+(?:run\s+)?(?:-\S+\s+)*(src/\S+\.cr)\b")
SHARD_REQUIRE = re.compile(r'^\s*require\s+"([^"./][^"]*)"', re.M)
SERIES_PAGE = re.compile(r"^\d+-.*\.md$")
SHELL = {"bash", "sh", "shell", "console", ""}
OPTIONAL_SHARDS = {"mysql", "pg", "kemal", "lucky", "amber", "azu", "athena"}  # shards CQL does not install
COMMAND_TIMEOUT = 600
PAGE_DIRECTORIES = ["docs", "examples", "playground"]
DEFINES_APP = re.compile(r"^\s*AppDB\s*=", re.M)
USES_APP = re.compile(r"\b(AppDB|User|Post|Comment|Profile)\b")

SCHEMA = """\
require "cql"
require "sqlite3"

AppDB = CQL::Schema.define(:app_db, adapter: CQL::Adapter::SQLite, uri: "sqlite3://./app.db") do
  table :users do
    primary :id, Int64, auto_increment: true
    text :name
    text :email
    integer :age, null: true
    boolean :active, default: false
    timestamps
  end
  table :posts do
    primary :id, Int64, auto_increment: true
    text :title
    bigint :user_id
    timestamps
  end
  table :comments do
    primary :id, Int64, auto_increment: true
    text :body
    bigint :post_id
    bigint :user_id
    timestamps
  end
  table :profiles do
    primary :id, Int64, auto_increment: true
    text :bio, null: true
    bigint :user_id
    timestamps
  end
end
"""

MODELS = {
    "User": """
class User
  include CQL::ActiveRecord::Model(Int64)
  db_context AppDB, :users
  property name : String
  property email : String
  property age : Int32?
  property active : Bool = false
  property created_at : Time?
  property updated_at : Time?
  has_many :posts, Post, foreign_key: :user_id

  def initialize(@name : String, @email : String, @age : Int32? = nil)
  end
end
""",
    "Post": """
class Post
  include CQL::ActiveRecord::Model(Int64)
  db_context AppDB, :posts
  property title : String
  property user_id : Int64
  property created_at : Time?
  property updated_at : Time?
  belongs_to :user, User, foreign_key: :user_id

  def initialize(@title : String, @user_id : Int64)
  end
end
""",
    "Comment": """
class Comment
  include CQL::ActiveRecord::Model(Int64)
  db_context AppDB, :comments
  property body : String
  property post_id : Int64
  property user_id : Int64
  property created_at : Time?
  property updated_at : Time?
  belongs_to :post, Post, foreign_key: :post_id
  belongs_to :user, User, foreign_key: :user_id

  def initialize(@body : String, @post_id : Int64, @user_id : Int64)
  end
end
""",
    "Profile": """
class Profile
  include CQL::ActiveRecord::Model(Int64)
  db_context AppDB, :profiles
  property bio : String?
  property user_id : Int64
  property created_at : Time?
  property updated_at : Time?
  belongs_to :user, User, foreign_key: :user_id

  def initialize(@user_id : Int64, @bio : String? = nil)
  end
end
""",
}
PRELUDE = SCHEMA + MODELS["User"] + MODELS["Post"]  # what a program that names only AppDB, User or Post gets


def defines_model(text, name):
    """Tell whether *text* declares the model *name* itself (a class that includes CQL or binds a table)."""
    declared = (r"^[ \t]*(?:abstract\s+)?(?:class|struct)\s+" + name
                + r"\b.*\n(?:.*\n){0,6}?\s*(?:include CQL::|db_context\b)")
    return re.search(declared, text, re.M) is not None


def prelude_for(text):
    """Return the prelude *text* needs: the schema and the shared models it does not define itself."""
    named = {name for name in MODELS if re.search(rf"\b{name}\b", text)} | {"User", "Post"}
    return SCHEMA + "".join(code for name, code in MODELS.items() if name in named and not defines_model(text, name))


@dataclass
class Block:

    """A fenced code block: its language, `{% code title %}`, first line in the page and marker."""

    page: str
    lang: str
    title: str | None
    start: int  # Markdown line of the first code line
    code: str
    marker: str | None
    reason: str = ""  # of a skip
    wrap: str = ""  # `class User`: the block is the inside of it

    @property
    def must_fail(self):
        """Tell whether the page says no line of the block compiles."""
        return self.marker in ("compile-fail", "compile-fail-block")

    @property
    def skipped(self):
        """Tell whether the page leaves the block out."""
        return self.marker == "skip"

    @property
    def problem(self):
        """Return what is wrong with the block's marker, or None."""
        if self.marker and self.marker not in MARKERS:
            return f"unknown marker `docs-check: {self.marker}`"
        if self.skipped and not self.reason.strip():
            return 'a skip needs a reason: <!-- docs-check: skip reason="..." -->'
        return None


def marked(text):
    """Split a marker's text into its word, skip reason and wrapping class."""
    attributes = dict(ATTRIBUTE.findall(text))
    word = ATTRIBUTE.sub("", text).strip()
    return word or None, attributes.get("reason", ""), attributes.get("in", "")


@dataclass
class Source:

    """A generated file and, per line range, the Markdown block it came from."""

    text: str = ""
    spans: list = field(default_factory=list)  # (first generated line, line count, page, first page line)

    def append(self, block):
        """Append *block*'s code, inside the class it is marked as part of, and record where it came from."""
        if block.wrap:  # an error on the wrapper's own lines is the block's
            self.spans.append((self.text.count("\n") + 1, 1, block.page, block.start))
            self.text += block.wrap + "\n"
        first = self.text.count("\n") + 1
        self.text += block.code + "\n"
        self.spans.append((first, block.code.count("\n") + 1, block.page, block.start))
        if block.wrap:
            self.spans.append((self.text.count("\n") + 1, 1, block.page, block.start + block.code.count("\n")))
            self.text += "end\n"

    def locate(self, line):
        """Return the (page, page line) a generated line came from, or None."""
        for first, count, page, start in self.spans:
            if first <= line < first + count:
                return page, start + line - first
        return None


@dataclass
class Check:

    """One command run in the scratch project after writing *files*."""

    label: str
    argv: list  # run in the scratch project
    files: dict  # path in the scratch project -> Source, written before argv runs
    refusal: list | None = None  # set when the command must fail: the fragments its output must hold, in order
    parts: list = field(default_factory=list)  # the blocks of a page's program (main.cr is built from them)
    entry: str | None = None  # of a tutorial fragment: the file its program requires first
    verdict: tuple | None = None  # (status, message) decided without running anything


def decided(status, block, message):
    """Build a check whose result is known from the page alone."""
    return Check(f"{block.page}:{block.start}", [], {}, verdict=(status, f"{block.page}:{block.start} {message}"))


def compile_check(label, entry, files):
    """Build a check that type-checks *entry* without generating code."""
    return Check(label, [CRYSTAL, "build", "--no-codegen", "--no-color", "--error-on-warnings", entry], files)


def run_check(label, entry, files):
    """Build a check that compiles and runs *entry*."""
    return Check(f"{label} (ran)", [CRYSTAL, "run", "--no-color", "--error-on-warnings", entry], files)


def blocks(page):
    """Return the fenced code blocks in *page*, in order, and its hidden setup blocks."""
    with open(page, encoding="utf-8") as text:
        lines = text.read().split("\n")
    found, title, marker, i = [], None, (None, "", ""), 0
    while i < len(lines):
        opening = FENCE_OPEN.match(lines[i])
        if opening or SETUP_OPEN.match(lines[i]):
            indent, lang = opening.groups() if opening else ("", "crystal")
            j = i + 1
            while j < len(lines) and not (FENCE_CLOSE.match(lines[j]) if opening else "-->" in lines[j]):
                if not opening and FENCE_OPEN.match(lines[j]):
                    break
                j += 1
            if not opening and (j == len(lines) or "-->" not in lines[j]):
                raise SystemExit(f"{page}:{i + 1}: this docs-check setup comment is not closed by --> before the "
                                 "next code block")
            code = "\n".join(line[len(indent):] if line.startswith(indent) else line for line in lines[i + 1:j])
            word, reason, wrap = marker if opening else ("setup", "", "")
            found.append(Block(page, lang, title, i + 2, code, word, reason, wrap))
            title, marker, i = None, (None, "", ""), j + 1
            continue
        comment = MARKER.search(lines[i])
        if comment:
            marker = marked(comment.group(1))
        elif lines[i].strip() and not lines[i].lstrip().startswith("{%"):
            marker = (None, "", "")
        titled = CODE_TITLE.search(lines[i])
        if titled:
            title = titled.group(1)
        i += 1
    return found


def starts_program(block):
    """Tell whether *block* begins a program of its own."""
    standalone = 'require "cql"' in block.code and not re.search(r'require\s+"\.', block.code)
    return standalone or block.marker == "new-program"


def with_prelude(source):
    """Prepend the prelude, or just `require "cql"`, when *source* needs it."""
    required, used = source.text.find('require "cql"'), source.text.find("CQL::")
    if USES_APP.search(source.text) and not DEFINES_APP.search(source.text):
        header = prelude_for(source.text)
    elif required < 0 or 0 <= used < required:  # missing, or after the first use
        header = 'require "cql"\n'
    else:
        return source
    offset = header.count("\n")
    spans = [(first + offset, count, page, start) for first, count, page, start in source.spans]
    return Source(header + source.text, spans)


def program(parts):
    """Return the source of a page's program: its blocks in order, after the prelude it needs."""
    source = Source()
    for block in parts:
        source.append(block)
    return with_prelude(source)


def program_check(parts):
    """Build the check that compiles a page's program."""
    first = parts[0]
    check = compile_check(f"{first.page}:{first.start}", "main.cr", {"main.cr": program(parts)})
    check.parts = parts
    return check


def fragments(message):
    """Split a quoted compiler message at its `...` elisions into the pieces the output must hold."""
    return [" ".join(piece.split()) for piece in message.split("...") if piece.strip()]


def refusals(block, following):
    """Return (page line, code line, message fragments) for each line of a compile-fail block."""
    lines = [(block.start + offset, line) for offset, line in enumerate(block.code.split("\n"))
             if line.strip() and not line.lstrip().startswith("#")]
    quoted = []
    if following is not None and following.lang == "text":
        quoted = [line[len("Error: "):] for line in following.code.split("\n") if line.startswith("Error: ")]
    if quoted and len(quoted) != len(lines):
        raise SystemExit(f"{block.page}:{block.start}: {len(lines)} lines must not compile, but the text block "
                         f"after them quotes {len(quoted)} `Error: ` lines")
    found = []
    for index, (number, line) in enumerate(lines):
        code, separator, comment = line.rpartition(" # ")
        if not separator:
            code, comment = line, ""
        found.append((number, code.rstrip(), fragments(quoted[index] if quoted else comment)))
    return found


def block_refusal(block, following, parts):
    """Return the job for a compile-fail-block: the program so far plus the whole block must not compile."""
    quoted = []
    if following is not None and following.lang == "text":
        quoted = [line[len("Error: "):] for line in following.code.split("\n") if line.startswith("Error: ")]
    comments = [line.rpartition(" # ")[2] for line in block.code.split("\n")
                if " # " in line and not line.lstrip().startswith("#")]
    noted = " ".join(line.strip().lstrip("# ") for line in block.code.split("\n") if line.lstrip().startswith("#"))
    if not quoted and not comments and "Error: " in noted:
        quoted = [noted.split("Error: ", 1)[1]]
    check = compile_check(f"{block.page}:{block.start} must not compile", "main.cr",
                          {"main.cr": program(parts + [replace(block, marker=None)])})
    check.refusal = [piece for message in quoted or comments[-1:] for piece in fragments(message)]
    return [check]


def refusal_jobs(block, following, parts):
    """Return one job per line of a compile-fail block: the program so far plus that line must not compile."""
    jobs = []
    for number, code, expected in refusals(block, following):
        line = Block(block.page, block.lang, None, number, code, None)
        source = program(parts + [line])
        check = compile_check(f"{block.page}:{number} must not compile", "main.cr", {"main.cr": source})
        check.refusal = expected
        jobs.append([check])
    return jobs


def page_jobs(page):
    """Return one single-check job per program on a non-tutorial page, per line that must not compile, per skip."""
    programs, others, found = [], [], blocks(page)
    for index, block in enumerate(found):
        if block.lang != "crystal":
            continue
        if block.problem:
            others.append([decided("FAIL", block, block.problem)])
        elif block.skipped:
            others.append([decided("SKIP", block, f"({block.reason})")])
        elif block.must_fail:
            following = found[index + 1] if index + 1 < len(found) else None
            so_far = programs[-1] if programs else []
            others += ([block_refusal(block, following, so_far)] if block.marker == "compile-fail-block"
                       else refusal_jobs(block, following, so_far))
        else:
            if not programs or starts_program(block):
                setup = []  # the hidden setup right before a starting block belongs to the program it starts
                while programs and programs[-1] and programs[-1][-1].marker == "setup":
                    setup.insert(0, programs[-1].pop())
                programs = [parts for parts in programs if parts] + [setup]
            programs[-1].append(replace(block, code=RELATIVE_REQUIRE.sub("", block.code)))
    return [[program_check(parts)] for parts in programs] + others


def fragment_check(parts, files, entry):
    """Build the check for an untitled tutorial block: the page's fragments so far, after the project's entry file."""
    block = parts[-1]
    check = compile_check(f"{block.page}:{block.start}", "docs_check_fragment.cr", dict(files))
    check.parts, check.entry = list(parts), entry
    return check


def tutorial_job(pages):
    """Return the checks that replay a tutorial: titled files written in order, commands and fragments compiled."""
    checks, files, seen, entry = [], {}, set(), None
    for page in pages:
        parts = []
        for block in blocks(page):
            if block.must_fail:
                raise SystemExit(f"{block.page}:{block.start}: compile-fail is not supported in a tutorial; "
                                 "show the error on a how-to page")
            if block.lang == "crystal" and block.problem:
                checks.append(decided("FAIL", block, block.problem))
            elif block.lang == "crystal" and block.skipped:
                checks.append(decided("SKIP", block, f"({block.reason})"))
            elif block.lang == "crystal" and block.marker == "setup":
                parts.append(block)
            elif block.lang == "crystal" and block.title and block.title.endswith(".cr"):
                source = Source()
                source.append(block)
                files[block.title] = source
                entry = entry if ran(checks) else block.title
            elif block.lang == "crystal":
                parts.append(block)
                checks.append(fragment_check(parts, files, entry))
            elif block.lang in SHELL:
                added = shell_checks(block, files, seen)
                checks += added
                entry = ran(added)[-1] if ran(added) else entry
        if parts and parts[-1].marker == "setup":
            checks.append(decided("FAIL", parts[-1], "a setup with no untitled block after it is never compiled"))
    entries = ran(checks)
    if entries:  # files changed after the last command still have to compile
        final = compile_check(f"{pages[-1]} (end of tutorial) crystal {entries[-1]}", entries[-1], dict(files))
        if (tuple(final.argv), tuple(sorted((p, src.text) for p, src in files.items()))) not in seen:
            checks.append(final)
    return checks


def ran(checks):
    """Return the entry files the commands among *checks* compile or run."""
    return [check.argv[-1] for check in checks if check.argv and check.argv[0] == CRYSTAL
            and check.entry is None and not check.parts]


def shell_checks(block, files, seen):
    """Compiles each `crystal src/x.cr` the block shows; a block marked run runs it, and runs its other lines too."""
    checks, run = [], block.marker == "run"
    for offset, line in enumerate(block.code.split("\n")):
        label = f"{block.page}:{block.start + offset} {line.strip()}"
        command = RUN_COMMAND.match(line)
        if command and command.group(1) in files:
            check = (run_check if run else compile_check)(label, command.group(1), dict(files))
        elif run and line.strip() and not line.lstrip().startswith("#"):
            check = Check(label, ["bash", "-c", line], dict(files))
        else:
            continue
        state = (tuple(check.argv), tuple(sorted((path, src.text) for path, src in files.items())))
        if "--no-codegen" not in check.argv or state not in seen:  # runs change the project: never skip one
            seen.add(state)
            checks.append(check)
    return checks


def jobs_for(pages):
    """Group *pages* into jobs: one per tutorial project, one per program elsewhere."""
    tutorials, jobs = {}, []
    for page in pages:
        directory, name = os.path.split(page)
        if page.startswith("docs/tutorials/") and name != "README.md":
            tutorials.setdefault(directory if SERIES_PAGE.match(name) else page, []).append(page)
        else:
            jobs += page_jobs(page)
    return [tutorial_job(sorted(series)) for series in tutorials.values()] + jobs


def stdlib_dirs():
    """Return the compiler's standard library directories."""
    out = subprocess.run(  # nosec B603 # nosemgrep - fixed arguments
        [CRYSTAL, "env", "CRYSTAL_PATH"], capture_output=True, text=True, check=True
    ).stdout
    return [d for d in out.strip().split(":") if d and d != "lib"]


def unresolved_shards(check, lib, stdlib):
    """Return the required shard names found neither in *lib* nor in the standard library."""
    names = {name.split("/")[0] for src in check.files.values() for name in SHARD_REQUIRE.findall(src.text)}
    return sorted(n for n in names if not os.path.exists(os.path.join(lib, n))
                  and not any(os.path.exists(os.path.join(d, n + ".cr")) or os.path.isdir(os.path.join(d, n))
                              for d in stdlib))


def to_page_locations(output, project, check):
    """Rewrite file:line references in compiler output to page:line."""
    for path, source in check.files.items():
        pattern = re.compile(r"(?:" + re.escape(os.path.join(project, path)) + r"|(?<![\w/.-])" + re.escape(path)
                             + r"):(\d+)")

        def replace(match, source=source):
            where = source.locate(int(match.group(1)))
            return f"{where[0]}:{where[1]}" if where else match.group(0)

        output = pattern.sub(replace, output)
    return output


def execute(check, project):
    """Write the check's files and run its command; return the finished process, or None after a timeout."""
    for path, source in check.files.items():
        os.makedirs(os.path.dirname(os.path.join(project, path)) or project, exist_ok=True)
        with open(os.path.join(project, path), "w", encoding="utf-8") as out:
            out.write(source.text)
    try:
        return subprocess.run(  # nosec B603 # nosemgrep - the compiler, or a command the docs tell readers to run
            check.argv, cwd=project, capture_output=True, text=True, check=False,
            stdin=subprocess.DEVNULL, timeout=COMMAND_TIMEOUT,
        )
    except subprocess.TimeoutExpired:
        return None


def failure(check, result, project):
    """Return the message for a command that failed: its last lines, located in the page."""
    if result is None:
        return f"{check.label}\n    timed out after {COMMAND_TIMEOUT} s"
    errors = to_page_locations(result.stdout + result.stderr, project, check).strip()
    return f"{check.label}\n" + "\n".join("    " + line for line in errors.splitlines()[-40:])


def perform(check, project, lib, stdlib, failed):
    """Run *check* and return its results: (status, message, blocks) each. *failed* holds the job's failed blocks."""
    if check.verdict:
        return [(*check.verdict, 1)]
    if check.argv[-1] == "docs_check_fragment.cr":
        return [perform_fragment(check, project, failed)]
    if check.parts:
        return perform_program(check.parts, project, lib, stdlib)
    unresolved = unresolved_shards(check, lib, stdlib)
    if unresolved and set(unresolved) <= OPTIONAL_SHARDS:
        return [("SKIP", f"{check.label} (needs shard {', '.join(unresolved)})", 1)]
    if unresolved:
        return [("FAIL", f"{check.label}\n    requires {', '.join(unresolved)}: not in lib/, stdlib or "
                 "OPTIONAL_SHARDS", 1)]
    result = execute(check, project)
    if check.refusal is not None and result is not None:
        return [(*refused(check, result), 1)]
    if result is not None and result.returncode == 0:
        return [("OK", check.label, 1)]
    return [("FAIL", failure(check, result, project), 1)]


def perform_fragment(check, project, failed):
    """Compile a tutorial's fragment after the page's earlier fragments that compiled; return its result."""
    source = Source(f'require "./{check.entry}"\n' if check.entry else "")
    for part in check.parts:
        if id(part) not in failed:
            source.append(part)
    check.files["docs_check_fragment.cr"] = source if check.entry else with_prelude(source)
    result = execute(check, project)
    if result is not None and result.returncode == 0:
        return "OK", check.label, 1
    failed.add(id(check.parts[-1]))
    return "FAIL", failure(check, result, project), 1


def failing_part(check, result, project):
    """Return the block of a page's program the compiler stopped in, or None when it cannot be told."""
    source = check.files["main.cr"]
    outputs = [result.stdout + result.stderr]
    if not MAIN_LINE.search(outputs[0]):  # the last frame is in lib/: ask for the whole trace
        traced = execute(replace(check, argv=check.argv[:-1] + ["--error-trace", check.argv[-1]]), project)
        outputs.append(traced.stdout + traced.stderr if traced else "")
    for line in (int(number) for output in outputs for number in MAIN_LINE.findall(output)):
        where = source.locate(line)
        for part in check.parts if where else []:
            if part.start <= where[1] <= part.start + part.code.count("\n"):
                return part
    return None


def perform_program(parts, project, lib, stdlib):
    """Compile a page's program; a block that fails is reported and left out, and the rest compiled again."""
    results, kept = [], []
    for part in parts:
        check = Check(f"{part.page}:{part.start}", [], {"main.cr": Source(part.code)})
        unresolved = unresolved_shards(check, lib, stdlib)
        if unresolved and set(unresolved) <= OPTIONAL_SHARDS:
            results.append(("SKIP", f"{check.label} (needs shard {', '.join(unresolved)})", 1))
        elif unresolved:
            results.append(("FAIL", f"{check.label}\n    requires {', '.join(unresolved)}: not in lib/, stdlib or "
                            "OPTIONAL_SHARDS", 1))
        else:
            kept.append(part)
    while kept:
        check = program_check(kept)
        result = execute(check, project)
        shown = sum(part.marker != "setup" for part in kept)
        if result is not None and result.returncode == 0:
            results.append(("OK", f"{check.label} ({shown} blocks)", shown))
            break
        culprit = failing_part(check, result, project) if result is not None else None
        if culprit is None:
            results.append(("FAIL", failure(check, result, project), max(shown, 1)))
            break
        check.label = f"{culprit.page}:{culprit.start}" + (" (setup)" if culprit.marker == "setup" else "")
        results.append(("FAIL", failure(check, result, project), 1))
        kept = [part for part in kept if part is not culprit]
    return results


def refused(check, result):
    """Return (status, message) for a command that must fail with the message the page quotes."""
    raw = result.stdout + result.stderr
    output = " ".join(raw.split())  # the compiler wraps a message over several lines
    if result.returncode == 0:
        return "FAIL", f"{check.label}\n    it compiles: the page says it does not"
    if not check.refusal:
        return "FAIL", f"{check.label}\n    the page quotes no compiler message for this line"
    position = 0
    for piece in check.refusal:
        position = output.find(piece, position)
        if position < 0:
            shown = "\n".join("    " + line for line in raw.strip().splitlines()[-12:])
            return "FAIL", f"{check.label}\n    the compiler does not say: {piece}\n{shown}"
        position += len(piece)
    return "OK", check.label


def run_job(checks, lib, stdlib, scratch):
    """Run a job's checks in order in one fresh scratch project."""
    project = tempfile.mkdtemp(dir=scratch)
    os.symlink(lib, os.path.join(project, "lib"))
    failed = set()
    return [(check, result) for check in checks for result in perform(check, project, lib, stdlib, failed)]


def kind(check, status):
    """Name the summary column a result counts in."""
    if check.refusal is not None:
        return "must-not-compile lines" if status == "OK" else "failed"
    if status == "SKIP":
        return "skipped with a reason" if check.verdict else "skipped for a missing shard"
    return "compiled" if status == "OK" else "failed"


def main():
    """Compile the examples in the given pages (default: README.md and docs/); exit 1 on a failure."""
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("-j", "--jobs", type=int, default=min(4, os.cpu_count() or 1))
    parser.add_argument("pages", nargs="*")
    args = parser.parse_args()
    pages = sorted(args.pages or ["README.md", *(os.path.join(root, name) for directory in PAGE_DIRECTORIES
                                                 for root, _, files in os.walk(directory)
                                                 for name in files if name.endswith(".md"))])
    jobs = jobs_for([os.path.normpath(p) for p in pages])

    scratch = tempfile.mkdtemp(prefix="cql-docs-")
    lib = os.path.join(scratch, "lib")
    os.makedirs(lib)
    for entry in os.listdir(os.path.join(ROOT, "lib")):
        os.symlink(os.path.realpath(os.path.join(ROOT, "lib", entry)), os.path.join(lib, entry))
    if not os.path.exists(os.path.join(lib, "cql")):
        os.symlink(ROOT, os.path.join(lib, "cql"))
    stdlib = stdlib_dirs()

    counts = dict.fromkeys(["compiled", "must-not-compile lines", "skipped with a reason",
                            "skipped for a missing shard", "failed"], 0)
    try:
        with concurrent.futures.ThreadPoolExecutor(args.jobs) as pool:
            for results in pool.map(lambda checks: run_job(checks, lib, stdlib, scratch), jobs):
                for check, (status, message, size) in results:
                    counts[kind(check, status)] += size
                    print(f"{status:<4} {message}", flush=True)
    finally:
        shutil.rmtree(scratch, ignore_errors=True)
    print("Blocks and commands: " + ", ".join(f"{count} {name}" for name, count in counts.items()))
    sys.exit(1 if counts["failed"] else 0)


if __name__ == "__main__":
    main()
