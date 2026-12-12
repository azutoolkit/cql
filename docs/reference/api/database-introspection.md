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

"Raises" is `CQL::Database::TableNotFound` (a `CQL::Error`); its message names the table and lists the ones the
database has, and `#table` is the name asked for.

## Value types

| Type | Fields |
| :--- | :--- |
| **`Table`** | `name`, `columns`, `column(name)` (nil when absent), `primary_key`, `indexes`, `foreign_keys`, `unique_constraints`, `checks`, `notes` |
| **`Column`** | `name`; `type`, the name of the Crystal type CQL reads it as (`"Int64"`; `"String"` for a type it does not know); `null?`; `default`, as the database reports it, as text; `primary?`; `unique?`, under a one-column `UNIQUE` constraint; `auto_increment?`; `collation`, the collation the column names (nil for the database's or, on MySQL, the table's own; SQLite's `BINARY` is nil); `comment` (nil when it has none; always nil on SQLite); `precision`, a timestamp's fractional digits when they are not what CQL declares by default (6 on PostgreSQL and CockroachDB, 3 on MySQL; always nil on SQLite), or the digits a decimal column (`type` is `"BigDecimal"`) keeps in all; `scale`, the digits a decimal keeps after the point (both nil for a decimal declared without a size) |
| **`Index`** | `name`, `columns` (every key in order; an expression's text for an expression key), `unique?`, `where` (the condition of a partial index, as the database stores it, else nil), `expressions` (the keys that are expressions), `partial?`, `expression?` |
| **`ForeignKey`** | `columns`, `references_table`, `references_columns`, `on_delete`, `on_update` (`"cascade"`, `"restrict"`, `"set_null"`, `"set_default"`, `"no_action"`) |
| **`UniqueConstraint`** | `columns`, `name` (nil when the database gives none) |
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

## What is and is not reported

- `indexes` holds the indexes CQL's table DSL can express: columns and expressions, ascending, partial or not, not
  owned by a primary key or `UNIQUE` constraint. PostgreSQL reports a condition and an expression as it stores them
  (`(deleted_at IS NULL)`, `lower((email)::text)`), SQLite as they were written. A descending or non-B-tree index,
  a PostgreSQL exclusion constraint, every MySQL `CHECK` and, on MySQL, an index on an expression are named in
  `Table#notes`, one sentence each, so `index?` is `false` for them. `index?` is `true` for a partial index on the
  columns asked for: read `Index#where` when the index must cover every row.
- A `UNIQUE` constraint on one column is that column's `unique?`; on several it is in `unique_constraints`. MySQL
  has one object for a unique index and a `UNIQUE` constraint, reported the same two ways.
- SQLite: a lone primary key declared exactly `INTEGER` (the rowid) is `Int32` and not null; any other primary
  key is nullable unless it says `NOT NULL`, as SQLite allows. A generated column is not listed.
- Views, sequences, enums and extensions are not read, except that MySQL lists a view among its tables.
- The specs run it on SQLite and PostgreSQL. MySQL and CockroachDB go through the same inspectors.

## See Also

- [Schema Dump and Validation](../../how-to/migrations/schema-dump-and-validation.md)
- [Migration DSL Reference](migration-dsl.md)
