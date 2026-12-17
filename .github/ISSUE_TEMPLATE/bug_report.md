---
name: Bug report
about: Wrong SQL, a wrong result or an error from CQL
title: ""
labels: ""
assignees: ""
---

**What happened**
What you ran, what you got and what you expected.

**A program that shows it**
The smallest schema, model and query that reproduce it. SQLite in memory is best when the bug is not specific to
another database.

```crystal
require "cql"

```

**The SQL and the error**
The output of `query.to_sql` (SQL and parameters) and the full error with its backtrace, if there is one. Remove
passwords and personal data from connection URLs and parameters.

**Versions**

- CQL (`shard.lock`):
- Crystal (`crystal --version`):
- Database and version (PostgreSQL, MySQL, SQLite, CockroachDB):
- Driver: CQL's native PostgreSQL driver, or the crystal-db driver shard and its version:
