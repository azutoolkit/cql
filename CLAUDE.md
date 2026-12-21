# CQL - Claude Code Guide

CQL is a type-safe query DSL and ORM for Crystal (SQLite, PostgreSQL, MySQL, CockroachDB).

## Commands

```bash
shards install --ignore-crystal-version   # install dependencies
crystal spec                              # full suite (Postgres/Redis specs go pending without servers)
crystal spec spec/core/query_spec.cr      # one file
crystal tool format --check src spec validation   # CI format check
crystal run lib/ameba/bin/ameba.cr -- -f progress ./src ./spec ./validation   # CI lint, as CI runs it
python3 script/docs/check_links.py && python3 script/docs/check_nav.py && python3 script/docs/gitbook_lint.py  # CI docs
python3 script/docs/check_versions.py     # CI docs: pins and Crystal floor in README/docs match shard.yml
python3 script/docs/compile_snippets.py docs/how-to/models/timestamps.md   # compile every example of a page (CI: all pages)
script/examples-check                     # CI: compile every program in examples/ and playground/
```

The `structure_dump` specs put a fake `pg_dump`/`mysqldump` on `PATH` (`spec/support/helpers/fake_executable.cr`), so
the suite needs neither tool installed.

## Required: code review before every commit

Every commit that changes `src/`, `spec/`, `playground/` or `benchmarks/` must be reviewed by the
`code-reviewer` agent (`.claude/agents/code-reviewer.md`, Claude Sonnet 5.5, high effort) **before**
it is created:

1. Stage the change and run the fast checks (`crystal spec` for the affected area, format check).
2. Launch the `code-reviewer` agent on the staged diff (`git diff --cached`).
3. Fix every **Blocking** finding, re-stage, and re-run the reviewer until it reports nothing
   blocking. Address or consciously reject each **Should fix**, and say why in the commit message
   or PR if you reject one.
4. Commit. Docs-only and changelog-only commits are exempt.

## Conventions

- Design for readability: apply SOLID and the patterns already in use (Visitor for SQL generation,
  Builder for queries/conditions, Strategy for dialects, Template Method for dialect defaults).
  Add a feature as a new AST node + visitor method + dialect hook, not as adapter `if`/`case`
  branches. Keep classes and methods small and single-purpose, avoid duplication and verbosity,
  and let names carry the meaning instead of comments.
- Values are always bound as parameters; identifiers go through `CQL::Identifier` or
  `Dialect#quote_identifier`. Never interpolate user input into SQL.
- A bug fix lands with a regression spec that fails without the fix.
- SQL assertions follow `spec/core/query_spec.cr`: `query.to_sql.should eq({sql, params})`.
- Only SQLite runs live in specs. Other dialects are verified with generated-SQL specs via
  `Expression::Generator.new(CQL::Adapter::Postgres)` and `query.to_sql(generator)`.
- Behavior changes are recorded under `[Unreleased]` in `CHANGELOG.md`.

## Documentation

- `docs/` follows Diátaxis (tutorials, how-to, reference, explanation). Every page must be listed in
  `docs/SUMMARY.md` and linked from its section `README.md`.
- A behavior change updates the matching docs page in the same change. Every class, method and option
  a page cites must exist in `src/`; prefer call shapes copied from `spec/`.
- Page shape, length limits per Diátaxis type, callout syntax (GitBook `{% hint %}`) and how to verify
  examples: `.claude/docs-style-guide.md`.

## Reviews go through Vintage

Changes to this repository are reviewed and landed in Vintage (https://vintage-90pk.onrender.com/azutoolkit).

- Push the branch, then open the review with the Vintage MCP tool `vintage_submit_changeset` (repository, head,
  title, intent, why, claims). For a new commit on an open review, push and call it again with `review`.
- Do not open a pull request with `gh` or the GitHub API unless the user asks for one. Vintage adopts a
  hand-opened pull request with the owner of the GitHub account as the review's author, and the author of a review
  cannot approve it: with one maintainer, nobody can. A review opened by the agent is approved by its supervisor.
- Follow the review with `vintage_wait_for_work`, and ask to land with `vintage_request_land` once its policy is met.
- A session without the Vintage tools pushes the branch and says so.
