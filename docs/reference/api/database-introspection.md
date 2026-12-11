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
