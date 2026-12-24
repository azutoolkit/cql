---
description: "schema.database: the tables, columns, keys, indexes and constraints a live database holds."
---

# Database Introspection Reference

`schema.database` returns a `CQL::Database`: a reader of the live database's catalog. `schema.tables` is what the
code declares; this is what is there.

{% code title="introspect.cr" %}
```crystal
db = AppDB.database

db.tables                         # => ["posts", "users"]
db.table?(:posts)                 # => true
db.column?(:posts, :slug)         # => false
db.primary_key(:posts)            # => ["id"]
db.index?(:posts, [:user_id])     # => true
db.columns(:posts).map(&.name)    # => ["id", "user_id", "title"]
```
{% endcode %}

- Nothing is cached: every call reads the catalog again, through the schema's connection. Inside
  `schema.transaction` it sees that transaction's DDL. A question about one table (`column?`, `index?`,
  `columns`) reads that whole table, a handful of queries: keep `db.table(:posts)` when you ask several.
- Names are `Symbol` or `String`, matched exactly as the database stores them, in the current database
  (PostgreSQL and CockroachDB: the current schema, the first of `search_path`).
- Read on SQLite, PostgreSQL, CockroachDB and MySQL, through the inspector each dialect names
  (`Dialect#schema_inspector`).

## Methods

| Method | Returns | Missing table |
| :--- | :--- | :--- |
| **`tables`** | `Array(String)`, sorted | |
| **`table?(name)`** | `Bool` | `false` |
| **`table(name)`** | `CQL::Database::Table` | raises |
| **`columns(table)`** | `Array(Column)`, in table order | raises |
| **`column?(table, column)`** | `Bool` | `false` |
| **`primary_key(table)`** | `Array(String)` in key order, empty without a key | raises |
| **`indexes(table)`** | `Array(Index)` | raises |
| **`index?(table, columns, unique: nil)`** | `Bool`: an index on exactly these columns, in this order | `false` |
| **`index?(table, name:, unique: nil)`** | `Bool`: an index of that name | `false` |
| **`foreign_keys(table)`** | `Array(ForeignKey)` | raises |
| **`unique_constraints(table)`** | `Array(UniqueConstraint)` | raises |
| **`checks(table)`** | `Array(Check)` | raises |
| **`views`** | `Array(View)`: views and materialized views, by name | |
| **`view?(name)`** | `Bool` | |
| **`view(name)`** | `View`; raises `CQL::Database::ViewNotFound` for a missing one | |
| **`enums`** | `Array(EnumType)`: the enum types of the current namespace, by name. Empty on SQLite and MySQL, which have none | |
| **`extensions`** | `Array(String)`: the names of the enabled extensions, sorted (PostgreSQL lists `plpgsql` too). Empty on MySQL and SQLite; CockroachDB is asked the same catalog query, which has not been run against a server | |
| **`extension?(name)`** | `Bool` | |
| **`schemas`** | `Array(String)`: the namespaces of the database, sorted, `pg_*`, `information_schema` and CockroachDB's `crdb_internal` left out. Empty on MySQL and SQLite | |
| **`schema?(name)`** | `Bool` | |
| **`enum?(name)`** | `Bool`, for a type of the current namespace: a qualified name (`"audit.mood"`) is never found | |

"Raises" is `CQL::Database::TableNotFound` (a `CQL::Error`); its message names the table and lists the ones the
database has, and `#table` is the name asked for.

## Value types

| Type | Fields |
| :--- | :--- |
| **`Table`** | `name`, `columns`, `column(name)` (nil when absent), `primary_key`, `indexes`, `foreign_keys`, `unique_constraints`, `checks`, `comment` (the table's comment; nil when it has none, always nil on SQLite; on CockroachDB it is read with PostgreSQL's `obj_description`, not verified against a CockroachDB server), `notes` |
| **`Column`** | `name`; `type`, the name of the Crystal type CQL reads it as (`"Int64"`; `"String"` for a type it does not know); `null?`; `default`, as the database reports it, as text; `primary?`; `unique?`, under a one-column `UNIQUE` constraint; `auto_increment?`; `collation`, the collation the column names (nil for the database's or, on MySQL, the table's own; SQLite's `BINARY` is nil); `comment` (nil when it has none; always nil on SQLite); `precision`, the fractional digits of a timestamp (or of a `TIME` column) when they are not what CQL declares by default (6 on PostgreSQL and CockroachDB, 3 on MySQL; always nil on SQLite), or the digits a decimal column (`type` is `"BigDecimal"`) keeps in all; `scale`, the digits a decimal keeps after the point (both nil for a decimal declared without a size); `size`, the length of a MySQL `VARCHAR` when it is not the 255 CQL declares by default, nil for any other column; `sql_type`, `CQL::SQLType::Text` for a `TEXT` column on MySQL, PostgreSQL and CockroachDB (`Timestamptz` for a `TIMESTAMPTZ` on the last two), else nil; `array?`, an array of `type` (PostgreSQL and CockroachDB, where `precision` and `scale` are the element's); `time_of_day?`, a `TIME` column (`type` is `"Time::Span"` on PostgreSQL and CockroachDB, `"String"` on SQLite; false on MySQL, whose `TIME` reads as an interval), with `precision` its fractional digits when not 6; `values`, the values of a MySQL `ENUM` column and nil for any other (elsewhere an enum column is a string column and a check, listed in `checks`); `enum_type`, the name of the PostgreSQL enum type the column (or the array's element) is of, `"audit.mood"` for a type of another namespace, nil for any other; such a column's `default` is the label alone (`"fine"`, not `'fine'::mood`; an array's is its literal, `"{sad,ok}"`). A column of a domain over an enum type is read as a plain string column. `generated` is the expression a generated column is computed from as the database keeps it (nil for a column that is written), and `stored?`, false for one computed when read |
| **`Index`** | `name`, `columns` (every key in order; an expression's text for an expression key), `unique?`, `where` (the condition of a partial index, as the database stores it, else nil), `expressions` (the keys that are expressions), `partial?`, `expression?` |
| **`ForeignKey`** | `columns`, `references_table`, `references_columns`, `on_delete`, `on_update` (`"cascade"`, `"restrict"`, `"set_null"`, `"set_default"`, `"no_action"`); `name`, the constraint's name (nil on SQLite, which does not report it); `deferrable`, `"immediate"` or `"deferred"` for a deferrable key and nil otherwise (read on PostgreSQL; CockroachDB goes through the same query, which has not been run against a CockroachDB server; always nil on SQLite and MySQL) |
| **`UniqueConstraint`** | `columns`, `name` (nil when the database gives none) |
| **`View`** | `name`; `definition`, the view's query as the database keeps it (PostgreSQL and MySQL rewrite it, SQLite keeps it as written); `materialized?` |
| **`EnumType`** | `name`; `values`, in the type's own order |
| **`Check`** | `condition`, as the database stores it (`(price > 0)` on PostgreSQL); `name` |

## Create and drop the database

| Method | Returns | Behavior |
| :--- | :--- | :--- |
| `CQL::Database.exists?(url, adapter)`, `db.exists?` | `Bool` | Whether the database the URL names is there (SQLite: the file) |
| `CQL::Database.create(url, adapter)`, `db.create` | `Bool` | Creates it; SQLite creates the file and its directories. `false` when it was already there |
| `CQL::Database.drop(url, adapter, force: false)`, `db.drop(force: false)` | `Bool` | Drops it; SQLite deletes the file and its `-wal`, `-shm` and `-journal`. `false` when there was none. `db.drop` closes the schema's connections first, and the schema is of no use afterwards |

```crystal
url = "postgres://app@localhost/shop_development"
CQL::Database.create(url, CQL::Adapter::Postgres) # => true
CQL::Database.create(url, CQL::Adapter::Postgres) # => false: already there
```

Use the class methods before a schema exists: building a `CQL::Schema` connects, so it cannot be how a missing
database is created. On a server the work runs over one short connection to the maintenance database of the
same server, with the URL's user and options and a pool of one (`postgres` on PostgreSQL, `defaultdb` on CockroachDB, none on
MySQL), and the database name is quoted, never interpolated bare.

`drop` raises `CQL::ProtectedEnvironmentError` when `CQL.config.env` is one of
`CQL.config.protected_environments` (`["production"]` unless you set it; compared whatever the case), before
anything is closed or dropped; `CQL_ALLOW_DESTRUCTIVE=1` in the environment lifts it for that one command. The
guard reads the environment's name, not the URL: a production host that runs without `CRYSTAL_ENV` is
`development` to it. `db.drop` closes the schema once nothing can refuse the drop any more, so after a drop the
server itself refuses, the schema stays closed; a schema bound to another connection or transaction keeps its
session, which PostgreSQL then counts as connected. `force: true` also ends the sessions
connected to the database (`DROP DATABASE ... WITH (FORCE)`, PostgreSQL 13 and later); without it PostgreSQL
refuses to drop a database others are connected to. MySQL and CockroachDB drop it either way (MySQL may wait
for open transactions that hold its tables). Two processes creating or dropping the same database at once
both succeed: one gets `true`, the other `false`. An in-memory SQLite URL or one naming a directory raises
`ArgumentError`, and a file that is neither empty nor a SQLite database is not deleted (`CQL::Error`). The
database name is read as the driver reads it: percent-decoded on PostgreSQL and CockroachDB, as written on
MySQL. The MySQL and CockroachDB statements are generated and have not been run
against a server.

## Set up, seed, reset, dump and load

| Method | Returns | Behavior |
| :--- | :--- | :--- |
| `schema.seeds { ... }` | `Nil` | Registers a seed block; several run in the order registered |
| `db.seed` | `Nil` | Runs the seed blocks in one transaction; one that raises leaves none of them behind |
| `db.migrate(config = MigratorConfig.new)` | `Nil` | Applies the pending migrations (`schema.migrator(config).up`) |
| `db.setup(config = MigratorConfig.new)` | `Bool` | Creates the database when missing, applies the pending migrations, and seeds when this call applied the database's first migrations; `true` when it ran the seeds |
| `CQL::Database.setup(url, adapter, config) { schema }` | `CQL::Database` | The same for a database that may not exist: creates it, then calls the block for the schema |
| `CQL::Database.reset(url, adapter, config, force: false) { schema }` | `CQL::Database` | Drops the database, then `setup`. Guarded like `drop` |
| `db.structure_dump(config = MigratorConfig.new)` | `String` | The structure as SQL, then one `INSERT` per row of the migration ledger |
| `db.structure_dump(path, config = MigratorConfig.new)` | `Nil` | Writes it to `path`, creating the directory |
| `db.structure_load(path)` | `Nil` | Runs the file against the database. Guarded like `drop`; `CQL::Error` when there is no file or it cannot be read |

The seed test is the ledger, not the file: `setup` seeds when the ledger was empty before it migrated and is not
afterwards. So a database without migrations is never seeded by `setup`, and neither is one whose seeds failed on
an earlier `setup` (the migrations stay applied): call `db.seed`. The migration lock does not cover the seeds, so
two processes that set up the same empty database at once can both seed it. A SQLite schema cannot be built for a file in a directory
that does not exist, so `db.setup` can create nothing there; use `CQL::Database.setup`.

`structure_dump` runs `pg_dump --no-comments --schema-only` on PostgreSQL and `mysqldump --no-data` on MySQL
with the schema's URL (see [Database Support](../database-support.md) for how the password travels) and reads
`sqlite_master` on SQLite: tables, then indexes, views and triggers, SQLite's own tables left out (the shadow
tables of a virtual table are not, so a dump of a database with one does not load). The ledger
rows follow, so a database loaded from the dump has nothing pending; a ledger name that is not a class name
raises `CQL::Error` instead of being written. On PostgreSQL the rows are preceded by `RESET search_path;`,
because `pg_dump` empties the search path for the rest of the file.

`structure_load` runs `psql --no-psqlrc --no-password --quiet --set=ON_ERROR_STOP=1 --single-transaction --file=<path>` on
PostgreSQL (a failed load leaves nothing) and feeds the file to `mysql` on MySQL (DDL commits as it runs, so a
failed load keeps what ran). On SQLite the file is split at the semicolons that end statements (not those in
strings, quoted names, comments or a trigger body) and run in one transaction. CockroachDB raises
`CQL::DialectError` for both. The tools must be installed and of a version that can talk to the server; a tool
that fails or is missing raises `CQL::Error` with what it printed. The MySQL command lines have been run against
a stand-in for the tool, not against a server.

## Tasks for a command line

`CQL::Tasks.run(args, url, adapter, io = STDOUT, config = MigratorConfig.new) { schema } : Int32` runs one task
named by `args.first`, with the rest as its arguments, and returns an exit code; it never raises and never exits.

| Task | Calls |
| :--- | :--- |
| `create` | `CQL::Database.create` |
| `drop [--force]` | `CQL::Database.drop` |
| `setup` | `CQL::Database.setup` |
| `reset [--force]` | `CQL::Database.reset` |
| `seed`, `migrate` | `db.seed`, `db.migrate(config)` |
| `rollback [n]`, `redo`, `status` | `migrator.rollback(n)` (1 by default), `migrator.redo`, `migrator.print_status(io)` |
| `pending` | `migrator.check_pending!`: writes `No migration is pending` (exit code 0), or the pending migrations (exit code 1) |
| `structure:dump [path]`, `structure:load [path]` | `db.structure_dump(path, config)`, `db.structure_load(path)`; `db/structure.sql` by default |
| `help`, `--help`, `-h`, or nothing | Lists the tasks; exit code 0 |

| Exit code | When |
| :--- | :--- |
| 0 | The task ran |
| 1 | The task raised: `<task> failed: <message>` is written to `io`, with the messages of what caused the error. Also when `io` itself cannot be written to, and when `pending` finds migrations that are not applied (it writes `2 migrations are pending: ...`, without `failed:`) |
| 2 | Unknown task, or an argument the task does not take (any argument for a task that takes none, a second one, `rollback` with anything but digits from 1 to 2147483647, a path that is empty or starts with `-`): the reason and the task list are written to `io`; nothing is built or connected |

The block is called at most once per run, by the tasks that need a schema (`create`, `drop` and `help` do not).
`CQL::Tasks.names` lists the task names. Results and failures go to the same `io`; the migrator's own progress
lines go to `STDOUT`, whatever `io` is. `structure:dump` replaces the file at its path, whatever it holds.

## What is and is not reported

- `indexes` holds the indexes CQL's table DSL can express: columns and expressions, ascending, partial or not, not
  owned by a primary key or `UNIQUE` constraint. PostgreSQL reports a condition and an expression as it stores them
  (`(deleted_at IS NULL)`, `lower((email)::text)`), SQLite as they were written. A descending or non-B-tree index,
  a PostgreSQL exclusion constraint, every MySQL `CHECK` and, on MySQL, an index on an expression are named in
  `Table#notes`, one sentence each, so `index?` is `false` for them. `index?` is `true` for a partial index on the
  columns asked for: read `Index#where` when the index must cover every row.
- A `UNIQUE` constraint on one column is that column's `unique?`; on several it is in `unique_constraints`. MySQL
  has one object for a unique index and a `UNIQUE` constraint, reported the same two ways.
- SQLite: a lone primary key declared exactly `INTEGER` (the rowid, kept in 64 bits) is `Int64` and not null; any other primary
  key is nullable unless it says `NOT NULL`, as SQLite allows. A generated column is not listed.
- `tables` lists tables only; views and materialized views are in `views`, sorted by name. The schema dump
  declares tables and names each view in a comment. `views` runs in the specs on SQLite and PostgreSQL; its MySQL
  (`INFORMATION_SCHEMA.VIEWS`, where a definition the account may not see reads as empty) and CockroachDB
  (`pg_views`, `pg_matviews`) queries have not been run against a server.
- Sequences are not read. The schema dump names each enabled extension but `plpgsql` in a comment, and does
  not name the namespaces. Enum types are read on PostgreSQL; the CockroachDB query (`pg_type`,
  `pg_enum`) is the same one and has not been run against a server.
- The schema dump writes a column of an enum type as `enum_column :mood, type: :mood` and names each type and
  its values in a comment: the type is created by a migration (`create_enum`), not by the schema file.
- The specs run it on SQLite and PostgreSQL. MySQL and CockroachDB go through the same inspectors.

## See Also

- [Schema Dump and Validation](../../how-to/migrations/schema-dump-and-validation.md)
- [Migration DSL Reference](migration-dsl.md)
