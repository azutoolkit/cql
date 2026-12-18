---
description: "Every deprecated CQL name, what replaces it, and how to move."
---

# Deprecations

A deprecated name still works and makes the compiler print `Warning: Deprecated ...` with the replacement, after the file, line and source of the call. It is removed only in the next major version. To list the calls in your code, build it and read the warnings:

```bash
crystal build --no-codegen src/app.cr 2>&1 | grep -B3 "Warning: Deprecated"
```

## Query Methods

One relation, `QueryBuilder(T)`, holds the query methods, and the model class offers each of them: `User.joins(:posts)` is `User.query.joins(:posts)`. The names below overlapped with a typed method. "Where" says on which they exist and are deprecated.

| Deprecated | Where | Use | Why |
| :--- | :--- | :--- | :--- |
| `where_like(:name, "%a%")` | class and relation | `where { name.like("%a%") }` | the block checks the column at compile time |
| `where_gt(:age, 5)` | relation | `where { age > 5 }` | same |
| `where_lt(:age, 5)` | relation | `where { age < 5 }`, or `where(age: ...5)` | same |
| `group_by(:role)` | class and relation | `group(:role)` | two names for one call; `group_by` with a block is the usual Enumerable name |
| `distinct(:role, as: String)` | class | `distinct_values(:role, as: String)` | `distinct` with no argument adds `DISTINCT` to the query; one name, one meaning |

A column chosen at run time cannot go in a typed block. Compare it on the SQL query the relation wraps, which still checks the name against the table and binds the value: `User.query.tap(&.query.where_gt(column, 5))`. Keep an allow list of the columns a caller may pick.

## Cache Middleware

Azu uses `CQL::Cache::Middleware::HTTP`: see [Use Per-Request Caching](../how-to/caching/per-request.md#hook-it-into-your-framework).

| Deprecated | Use | Why |
| :--- | :--- | :--- |
| `CQL::Cache::Middleware::Azu::Handler` | `CQL::Cache::Middleware::HTTP` | a subclass that adds nothing |
| `CQL::Cache::Middleware::Azu::Controller` | mount `CQL::Cache::Middleware::HTTP` in the app's handlers | it registers `before_action`/`after_action`, which Azu endpoints do not have |
| `CQL::Cache::Middleware::Azu.setup!(app)` | `app.start(app.default_handlers + [CQL::Cache::Middleware::HTTP.new] of HTTP::Handler)` | `Azu::App` has no `use`, so it does not compile with one; `Azu::HandlerPipeline#use` still accepts the handler |

## Other Names

| Deprecated | Use | Why |
| :--- | :--- | :--- |
| `CQL::Performance::Config::Reporting#auto_generate?`, `#auto_generate=`, `#interval`, `#interval=` | call a reporter yourself | nothing reads them, so they have no effect |
| `Schema#gen` | `Schema#new_generator` | two names for one call |
| `cascade: true` on `CQL::ActiveRecord::Relations::Collection` and `ManyCollection` | `dependent: :destroy` on the association | `dependent:` names every strategy; `cascade` logs a warning when the collection is built, not when the program compiles |

## Migration DSL

The earlier names of the table and alter verbs (`create_index`, `drop_index`, `drop_column`, `drop_foreign_key`, `unique_constraint`, `check_constraint`) are listed in [Migration DSL: Deprecated names](api/migration-dsl.md#deprecated-names).
