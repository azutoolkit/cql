---
description: "How CQL makes the unsafe version of a query hard to write, and where the responsibility passes back to you."
---

# Safety Guardrails

For the steps, see [Use Raw SQL Fragments Safely](../how-to/advanced-sql/raw-fragments.md) and [Write Typed Queries](../how-to/querying/typed-where-dsl.md).

| Layer | Protects against | Where it stops |
| :--- | :--- | :--- |
| Values are bound as parameters | A value rewriting the statement | The text of a raw fragment or of `Schema#exec` |
| Identifiers are resolved, validated or quoted | A name smuggling SQL into the statement's structure | Names your own code and schema define |
| Typed queries and associations are checked by the compiler | Unknown columns, mismatched types and keys | The live database |
| An opt-in mapping check | Models that drifted from the schema | Runs only when switched on, after other top-level code |

## Values Never Become SQL Text

A value passed to `where`, `insert`, `update`, `delete` or the typed DSL never becomes part of the SQL text. The statement holds a placeholder and the value travels separately:

```crystal
sql, values = AppDB.query.from(:users).where(name: "admin' OR '1'='1").to_sql
sql    # => "SELECT users.id, ... FROM users WHERE users.name = ?"
values # => ["admin' OR '1'='1"]
```

The hostile string stays a string, which is why `to_sql` returns SQL and parameters as a pair.

Raw fragments follow the same rule. `where("lower(email) = ?", email)`, `where("age > :age", age: 18)` and `raw(...)` inside a `CQL::Query` `where { }` block (`CQL.raw(...)` in a model's typed block) bind every value. Arrays expand to `IN (?, ?)` lists, and placeholders inside quoted text and comments are left alone. A mistake raises `ArgumentError` instead of dropping a value: a wrong number of values, named values for a `?` fragment, an empty array, or `?` and `:name` mixed in one fragment.

**Your side of the contract:** the text of a fragment must be a literal in your source. Binding protects the values, not the fragment.

<!-- docs-check: setup
params = {"email" => "Ada@Example.com"}
-->

```crystal
# ✅ The value is bound
User.query.where("lower(email) = ?", params["email"].downcase)

# ❌ User input becomes SQL
User.query.where("lower(email) = '#{params["email"]}'")
```

## Identifiers Cannot Be Bound

Table, column, alias and constraint names are part of the statement's structure, so a driver cannot take them as parameters. CQL handles them in three ways.

### Resolved Against the Schema

Column names given to `where(attr: value)`, `order` and similar methods are looked up in the query's tables. An unknown name raises `CQL::UnknownColumnError` ("Table :users declares no column :bogus ...") before any SQL exists, so `order(params["sort"])` with a bogus value fails instead of injecting. You still handle the error and keep an allow list: a real column the user should not sort by is still a real column. Do not send the error's message to the caller: it lists the declared columns (up to 12) and the closest name, which is help for a developer and a map of the schema for anyone else.

### Validated With `CQL::Identifier`

Names that are not schema columns, such as aliases and constraint names, must look like a plain identifier:

```crystal
CQL::Identifier::PATTERN                      # => /\A[A-Za-z_][A-Za-z0-9_]*\z/
CQL::Identifier.valid?("n")                   # => true
CQL::Identifier.valid?("n; DROP TABLE users") # => false
CQL::Identifier.validate!("total", "alias")   # => "total"
CQL::Identifier.validate!("a b", "alias")
# ArgumentError: Invalid alias "a b": only letters, digits and underscores are allowed, and it must not start with a digit
```

`validate_qualified!` also accepts one `schema.name` qualifier. CQL validates:

- aliases: aggregates (`count(:id, as: :n)`), subqueries (`from(subquery, as: :recent)`) and window functions;
- CTE names;
- DDL names: index, foreign key, unique and check constraint names, rename targets, the column `remove_column` drops, and the table and column names a foreign key references, in `CREATE`/`DROP INDEX`, `ADD`/`DROP FOREIGN KEY`, `RENAME TABLE`/`COLUMN`, `DROP COLUMN` and the constraints of `CREATE TABLE`. `DROP INDEX` also accepts a schema qualifier.

A name with a hyphen, dot, space or non-ASCII character fails early with a message instead of producing broken SQL; create such an object with a plain name and rename it in the database by hand.

### Quoted, When You Opt In

With `quote_identifiers: true`, table, column and alias names in queries, DML and DDL (`CREATE`, `ALTER`, `DROP`, `TRUNCATE`, indexes and constraints) are wrapped by the dialect's `quote_identifier`, which doubles any embedded quote character. A table or column named after a reserved word, or a column whose name holds a space, can then be created, altered and dropped through CQL. Index and constraint names must still be plain identifiers; they are checked first and then quoted, so an index or foreign key on a column like `"line item"` needs an explicit `name:`. The condition of a `check` is SQL you write and goes into the statement as it is, so never build it from input:

<!-- docs-check: new-program -->
```crystal
AppDB = CQL::Schema.define(:app_db, adapter: CQL::Adapter::MySql, uri: ENV["DATABASE_URL"], quote_identifiers: true) do
  table :orders do
    primary :id, Int64
    column :order, Int32
  end
end

AppDB.query.from(:orders).select(:order).where(order: 1).to_sql
# => {"SELECT `orders`.`order` FROM `orders` WHERE `orders`.`order` = ?", [1]}
```

| Dialect | `quote_identifier("order")` |
| :--- | :--- |
| PostgreSQL, SQLite, CockroachDB | `"order"` |
| MySQL | `` `order` `` |

Quoting lets reserved words such as `order` work as names. It is off by default so existing SQL does not change. `schema_dump` still refuses a database whose names need quoting: the schema file it writes does not set the flag.

## Raw SQL Is a Deliberate Exit

`Schema#exec(sql)` sends a string to the database as it is, for DDL and statements you write by hand. If its text is built from user input, nothing stops an injection, so prefer the query builder or a fragment with bound values, and review every `exec` call site.

## The Compiler Catches Shape Mistakes

An unknown column or a wrongly typed value in a typed `where { }` or `order_by`, a keyword key that is not a column (`where(agee: 30)`, `create!(nmae: "A")`), a value that cannot be bound, and an association whose foreign key is missing or has the wrong type (even when the target model is defined later) are compile errors; [Write Typed Queries](../how-to/querying/typed-where-dsl.md#let-the-compiler-catch-mistakes) shows the query errors and [Error Codes](../reference/error-codes.md#compile-time-errors) lists every message.

## An Opt-In Check Compares Models With the Schema

The compiler does not compare a model with its schema definition. With `CQL_VALIDATE_SCHEMA_MAPPINGS=1`, each model's getter types are compared with its schema's column types, and a mismatch raises a `CQL schema mapping error`. The check is emitted at the end of the program, after all other top-level code, so an application that starts a blocking server never reaches it; run it from a program that only requires the models, such as a CI step. It is opt-in because models may legitimately omit columns or hold `nil` before an id is assigned. See [Dump and Validate Your Schema](../how-to/migrations/schema-dump-and-validation.md).

## Personal Data Stays Out of CQL's Logs and Errors

Bound values are often personal data. What CQL logs, records or raises leaves them out unless you opt in:

| Where | By default | With values when |
| :--- | :--- | :--- |
| Telemetry events | `event.params` is `nil` | `CQL::Telemetry.capture_params` is on |
| The native PostgreSQL driver's `db` Debug log | the query and `args_count` | `capture_params` is on |
| The [SQL log](../how-to/observability/query-profiler.md#log-sql), the profiler's reports and `CQL::Performance.metrics.to_json` | no values (the profiler keeps them in memory); a failed statement as its class and driver code, `SQLite3::Exception (code 19)` | `logging.include_params` is on: values cut to `max_param_length`, the driver's full message |
| A failed insert | not logged | never |
| `RelationError` and `ScopeError` messages | the wrapped error's class | never (the wrapped error is the `cause`) |
| Native PostgreSQL driver error messages | no credentials or values; the server's wording only for value-free SQLSTATE classes | never |

Drivers echo values unquoted too (a trigger's `RAISE` text, `Key (email)=(alice@x.io)`), hence class and code. A literal in the SQL text is not bound, so every log keeps it.

### What Can Still Carry Values

- **Cause chains.** A wrapped error keeps its message, and `Log.error(exception: ex)` or an unhandled exception prints it after `Caused by:`.
- **Driver exceptions.** A rejected statement raises the driver's own exception, and telemetry's statement `event.error` is always that one: `SQLite3::Exception`, `PQ::PQError`, MySQL's `Duplicate entry 'alice@example.com'`. A [constraint violation](../reference/error-codes.md#constraint-violations) is raised as a `CQL::ConstraintError` instead (also a transaction event's `error`), with the same message and the driver's error as `cause`, so MySQL's duplicate value is still in it. Redact its message before you log it. The native driver's `ServerError#server_message` and `#detail` keep the server's wording.
- **crystal-db's Debug log.** The SQLite, MySQL and `pg` shard drivers list bound values when `db` logs at Debug, and a linked `pg` shard takes `postgres://` whatever the require order. Bind `db` at Info or above in production.
- **The opt-ins.** `capture_params` and `include_params` put values back in events and logs; keep them for development. See [Telemetry](../how-to/observability/telemetry.md#capture-parameters-and-tag-events).

### Pooled Sessions Outlive Their Tenant

A pooled connection keeps what its last borrower set: `set_config` values that row-level security reads, `SET ROLE`, `search_path`, temporary tables, advisory locks. On the native engine (`AsyncEngine`, `EngineSource`), `pool_reset=discard_all` in the URL runs `DISCARD ALL` on every return, at a round trip and fresh prepares per borrow; crystal-db's pool cannot reset and refuses the key. See [Setup and Reset Hooks](../how-to/postgres-native/async-engine.md#setup-and-reset-hooks).

## What CQL Does Not Do

- It does not sanitize the text of raw fragments or of `Schema#exec`.
- It does not check authorization. A well-formed query for the wrong tenant is still a valid query.
- It does not validate identifiers from your own code and schema definitions, only the places above where a name could come from outside.

## Further Reading

- `spec/security/ddl_identifier_spec.cr` and `spec/security/sql_injection_spec.cr` show the rules as executable examples.
- [Filter with Where Clauses](../how-to/querying/filter-records.md)
