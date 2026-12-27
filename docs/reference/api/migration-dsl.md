---
description: "Every method of the migration class, the table builder, the alter-table builder, the migrator and its config, with defaults and the SQL they produce."
---

# Migration DSL Reference

## Migration class

A migration describes itself once in `change`, or in both directions with `up` and `down`.

```crystal
class CreateUsers < CQL::Migration(20250125001401)
  def change
    create_table :users do
      primary :id, Int64, auto_increment: true
      column :name, String
      column :email, String
      column :active, Bool, default: true
      timestamps
      index :email, unique: true
    end
  end
end
```

The same migration with both directions written out:

```crystal
class CreateUsers < CQL::Migration(20250125001401)
  def up
    schema.table :users do
      primary :id, Int64, auto_increment: true
      column :name, String
      column :email, String
      column :active, Bool, default: true
      timestamps
      index [:email], unique: true
    end
    schema.users.create!
  end

  def down
    schema.users.drop!
  end
end
```

| Member | Meaning |
| :--- | :--- |
| `class Name < CQL::Migration(V)` | `V` is an integer literal (usually a timestamp). Defining the class registers it in `CQL::Migrator.migrations`. |
| `def change` | The changes, written forward with the [migration verbs](#migration-verbs). Applying runs them as written; rolling back records them without touching the database, then undoes them last first. A change with no inverse raises `CQL::IrreversibleMigration` before anything runs. |
| `def up`, `def down` | The two directions written by hand; they win over `change`. A migration with `up` and no `down` (and no `change`) raises `CQL::IrreversibleMigration` on rollback; one with neither `change` nor `up` raises `CQL::MigrationError` when applied. To refuse a rollback yourself, raise from `down`. |
| `disable_ddl_transaction!` | Runs `up` alone, outside the DDL transaction the run's other migrations share and outside the migration lock, for statements a transaction refuses (PostgreSQL's `CREATE INDEX CONCURRENTLY`). The migrations before it stay applied when it fails, and what it did before failing stays too. Run one migrator at a time while it is pending: two at once can both run it. Inside a transaction you opened, it runs in that transaction. `down` runs the same way: alone, outside the lock and any transaction of the rollback, and its ledger row is removed after it (an error when another migrator removed the row meanwhile). |
| `schema` | The `CQL::Schema` the migrator runs on. |
| `Name.version` | `V` as `Int64`. |

### Migration verbs

Methods of the migration itself, for `change` (they also work in `up` and `down`, where they run as written).

| Verb | Applying | Rolling back |
| :--- | :--- | :--- |
| **`create_table(name, comment: nil) { ... }`** | Declares the table with the [table builder](#table-builder) and creates it with its indexes and comments. `comment:` is the [table's comment](#comments) | Drops it and forgets the declaration |
| **`drop_table(name) { ... }`** | Drops the table and forgets the declaration | Declares the table the block defines and creates it |
| **`drop_table(name)`** | The same, for a table the schema need not declare | Raises `CQL::IrreversibleMigration`: give the definition in a block |
| **`change_table(name) { ... }`** | `schema.alter(name) { ... }`: the [alter-table builder](#schemaalter) | The [inverse](#inverses) of each change, last first; raises when one was not told what it undoes |
| **`add_column(table, ...)`**, `add_index(table, ...)`, `rename_table(old, new)` and every other alter-table method, table first | A `change_table` block with that one change | As `change_table` |
| **`add_reference(table, name, ...)`** | [`add_reference`](#schemaalter) in a `change_table` block of its own | Drops the foreign key, the index and the column |
| **`remove_reference(table, name, ...)`** | [`remove_reference`](#schemaalter) in a `change_table` block of its own | Adds the column, its index and its foreign key back, from the arguments given |
| **`create_join_table(first, second, table_name: nil, columns: nil, type: Int64) { ... }`** | Creates `<first>_<second>` (the two names in alphabetical order) with one required key column per table (`posts` gives `post_id`), a foreign key each and one unique index on the pair. The block adds more to the table and takes no argument. The index serves lookups by the first column: add `index :tag_id` in the block for the second | Drops it |
| **`drop_join_table(first, second, table_name: nil, columns: nil, type: Int64) { ... }`** | Drops the table `create_join_table` creates for the same arguments | Creates it again: the arguments and the block say what it was, so give the block `create_join_table` had |
| **`reversible { \|dir\| dir.up { ... }; dir.down { ... } }`** | Runs the `dir.up` block | Runs the `dir.down` block, in the place the `reversible` has among the other changes |
| **`revert { ... }`** | Undoes the changes of the block, last first, as a rollback of them would; raises `CQL::IrreversibleMigration` before anything of the block runs when one has no inverse | Runs the block as written, in the place the `revert` has among the other changes. The block is recorded like a rollback: its tables must be declared in the schema, and a concurrent index change in it needs `disable_ddl_transaction!` on this migration (refused before anything runs otherwise) |
| **`revert(MigrationClass)`** | Undoes that migration: its `down`, or its `change` undone (`CQL::IrreversibleMigration` for one with only `up`) | Applies that migration again (its `up`). Both run inside this migration's transaction, whatever `disable_ddl_transaction!` the other class has; a hand-written `down` is run as it is, with no check beforehand |
| **`say(message, subitem = false)`** | Writes `-- message` (`   -> message` for a subitem) to the migrator's output | Writes it when the changes around it are undone |
| **`announce(message)`** | Writes a heading, `== ClassName: message ===...` (75 characters wide) | The same, at its place |
| **`say_with_time(message) { ... }`** | Says the message, runs the block, says the seconds it took and, when the block returns an integer, `n rows`. Returns the block's value | Says the message at its place and records the verbs of the block; no time is said. The block itself runs while `change` is recorded, so a statement of your own in it belongs in a `dir.up` block |
| **`suppress_messages { ... }`** | Runs the block with `say`, `announce` and `say_with_time` silent, a migration it reverts included | The same, also for a `dir.down` or `revert` block inside it, which runs later |
| **`execute(sql)`** | `schema.exec(sql)` | Raises `CQL::IrreversibleMigration` outside a `dir.up` / `dir.down` block |

```crystal
class AddSlugToPosts < CQL::Migration(20250126090000)
  def change
    change_table :posts do
      add_column :slug, String, null: true
      remove_column :legacy_title, String, null: true # the type makes it reversible
    end
    reversible do |dir|
      dir.up { execute "UPDATE posts SET slug = lower(title)" }
      dir.down { } # the column goes, so there is nothing to undo
    end
    add_index :posts, :slug, unique: true
  end
end
```

Rolling back runs `change` once to record it, so code in `change` that is not one of these verbs (a direct `schema.exec`, a model call) runs in both directions: put it in `reversible`. Verbs inside a `dir.up` or `dir.down` block run as written. Recording touches neither the database nor the schema: it works on copies of the table declarations, and a later verb sees a column or table an earlier one made. A change with no inverse raises `CQL::IrreversibleMigration` before anything runs.

A rollback reads the schema as the migration left it, which is what it holds after `up` in the same process and what an application's schema file declares: `rename_column :posts, :title, :headline` rolls back from a schema that declares `headline`, `rename_table :posts, :articles` from one that declares `articles`. The schema has to declare the table, as for `schema.alter`; `add_column` and a `remove_column` that gives the type do not need the column declared, the other verbs read it from the declaration. One case cannot be resolved and raises before anything runs: a verb that names a table or column which a later change of the same `change` renames or removes (`add_column :posts, ...` followed by `rename_table :posts, :articles`). Split the migration in two, or write `up` and `down`. The same goes for `rename_table` inside a `change_table` block: rename with `rename_table :posts, :articles` on its own. And since the declarations are read as they stand, a newer migration rolled back in the same run has to leave them right: a hand-written `down` that changes tables with `schema.exec` leaves them stale for the `change` rolled back after it.

As each inverse runs, the declaration of its table follows it; when the surrounding transaction rolls back, the declarations go back with it. Where DDL is not transactional (MySQL, CockroachDB), an undo that fails halfway leaves the database partly rolled back, as a hand-written `down` does, and the declarations follow the steps that ran whole (a `change_table` block is one step: when its undo fails between two statements, its table's declaration is not updated). `create_table` replaces a table the schema already declares under that name, as `schema.table` does, and rolling it back removes the declaration (`schema.posts` then raises `CQL::UnknownTableError` until the table is declared again). `schema.alter` and `schema.table` remain the schema-level calls and work in `up` / `down` as before; they are not recorded, so do not call them from `change`.

### Database objects

Verbs for what is not a table. They are methods of the migration and, with the same arguments, of the schema
(`schema.create_view ...`), where they run as written.

| Verb | Applying | Rolling back |
| :--- | :--- | :--- |
| **`create_view(name, query, or_replace: false)`** | `CREATE VIEW <name> AS <query>`. `or_replace: true` writes `CREATE OR REPLACE VIEW` (SQLite raises) | `DROP VIEW`; with `or_replace: true` raises `CQL::IrreversibleMigration` |
| **`drop_view(name, query = nil)`** | `DROP VIEW <name>` | Creates the view from *query*; raises `CQL::IrreversibleMigration` without one |
| **`create_materialized_view(name, query, with_data: true)`** | `CREATE MATERIALIZED VIEW`; `with_data: false` adds `WITH NO DATA`, on a line of its own | `DROP MATERIALIZED VIEW` |
| **`refresh_materialized_view(name, concurrently: false)`** | `REFRESH MATERIALIZED VIEW [CONCURRENTLY]` | Nothing |
| **`drop_materialized_view(name, query = nil, with_data: true)`** | `DROP MATERIALIZED VIEW` | Creates the view from *query* (its indexes are not restored); raises without one |
| **`create_enum(name, values)`** | `CREATE TYPE <name> AS ENUM ('a', 'b')`; a value listed twice, or an empty one, raises `ArgumentError` | `DROP TYPE` |
| **`drop_enum(name, values = nil)`** | `DROP TYPE <name>` | Creates the type from *values*; raises `CQL::IrreversibleMigration` without them |
| **`add_enum_value(name, value, before: nil, after: nil)`** | `ALTER TYPE <name> ADD VALUE '<value>' [BEFORE \| AFTER '<other>']`; both `before:` and `after:` raises `ArgumentError` | Raises `CQL::IrreversibleMigration`: PostgreSQL cannot remove a value from an enum type |
| **`rename_enum_value(name, from:, to:)`** | `ALTER TYPE <name> RENAME VALUE '<from>' TO '<to>'` | Renames it back |
| **`enable_extension(name)`** | `CREATE EXTENSION IF NOT EXISTS "<name>"`: enabling one that is enabled changes nothing | `DROP EXTENSION IF EXISTS`, also when the extension was enabled before the migration |
| **`disable_extension(name)`** | `DROP EXTENSION IF EXISTS "<name>"`, without `CASCADE`: the database refuses while something uses it | Enables it |
| **`create_schema(name)`** | `CREATE SCHEMA <name>`, a namespace | `DROP SCHEMA` |
| **`drop_schema(name)`** | `DROP SCHEMA <name>`, without `CASCADE`: the database refuses one that holds something | Creates it, empty |

- *name* is a `Symbol` or `String`, validated as an identifier; `"reports.totals"` names a view in another
  database (MySQL) or namespace (PostgreSQL).
- *query* is a `String`, written into the statement as it is (a closing `;` is dropped), or a `CQL::Query` that
  binds no value; one that does raises `ArgumentError`. It is trusted SQL, like a check's condition.
- Materialized views and enum types exist on PostgreSQL and CockroachDB; MySQL and SQLite raise their
  `UnsupportedFeatureError`. See [Database Support](../database-support.md#schema-changes).
- Enum values are written as escaped literals. A column of an enum type is `enum_column :mood, type: :mood` in a
  table block and `add_column :mood, String, enum_type: :mood, null: true` in `schema.alter`; see
  [Column types](#column-types).
- PostgreSQL does not let a value added by `add_enum_value` be used before the transaction that added it
  commits, and a migration runs in one: use the value in a later migration, or call `disable_ddl_transaction!`.
- Extensions are PostgreSQL's: CockroachDB, MySQL and SQLite raise. An extension's name holds letters, digits,
  underscores and hyphens (`"uuid-ossp"`) and is always written quoted.
- Namespaces exist on PostgreSQL and CockroachDB; MySQL (where a schema is a database) and SQLite raise. A
  view or an enum type goes into one by its qualified name (`create_enum "audit.mood", ...`). A table does
  not: `table :"audit.events"` is not supported, and a table of another namespace is reached by setting the
  connection's `search_path`.
- A rollback writes every inverse before it runs the first, so a verb that has none, or that the database
  cannot do, raises with nothing changed.

## Schema methods used in migrations

| Method | Behavior |
| :--- | :--- |
| **`schema.table(name, as: nil, comment: nil) { ... }`** | Declares (or replaces) the table in the schema with the [table builder](#table-builder); runs no SQL. `comment:` is the [table's comment](#comments). Returns the `CQL::Table`. |
| **`schema.<name>`**, `schema.fetch_table(name)`, `schema.tables[:name]` | The declared table. `schema.<name>` and `fetch_table` raise `CQL::UnknownTableError` for one that is not declared, naming the declared tables and the closest; `tables[:missing]` raises `KeyError`. `table.<name>` and `table.fetch_column(name)` do the same for columns with `CQL::UnknownColumnError`. |
| **`schema.alter(name) { ... }`** | Runs the [alter-table builder](#schemaalter) statements; `CQL::Schema::Error` if the table is not declared. |
| `schema.build` | `create_statements` of every declared table. |
| `schema.create_view(...)`, `drop_view`, `create_materialized_view`, `refresh_materialized_view`, `drop_materialized_view` | The [database object](#database-objects) verbs, run as written. |
| `schema.exec(sql)` | Runs one raw statement. |
| `schema.ddl_transaction { ... }` | Transaction (a SAVEPOINT when nested) on SQLite and PostgreSQL; bare on MySQL and CockroachDB, where it raises `CQL::DialectError` inside an open transaction. |

## Table builder

Methods available inside `schema.table :name do ... end` (and on a `CQL::Table`).

### Columns

| Method | Crystal type | Defaults |
| :--- | :--- | :--- |
| **`primary(name, type = Int32, auto_increment = true)`** | `type` | `auto_increment: false` makes a plain primary key. A bare `primary` declares `id`, `Int32`. |
| **`primary_key(columns : Array(Symbol))`** | | A primary key over several columns, in the order given: `primary_key [:order_id, :line]` writes `PRIMARY KEY (order_id, line)` in `CREATE TABLE`. Write it after the columns it names; they become required. A table has this or `primary`, not both (`ArgumentError`), none of its columns is generated by the database, and one column is refused: use `primary`. A foreign key to the table without `references_columns:` points at these columns. A model maps it with `Model({Int64, Int32})` and `db_context ..., primary_key: [:order_id, :line]` (see [Use Composite Primary Keys](../../how-to/models/composite-primary-keys.md)); a model mapping one of its columns raises `CQL::ActiveRecord::SchemaMappingError`. `Insert#last_insert_id` raises `ArgumentError` for it (insert with `commit`, or `back` the columns). Removing one of the key's columns in `schema.alter` clears the key in the declaration, as PostgreSQL drops it (MySQL keeps a key of the remaining columns). MySQL needs a length for a text column in a key: use `varchar` with `size:`. The schema dump does not keep an identity or `AUTO_INCREMENT` of a column in a composite key |
| **`column(name, type, as: nil, null: false, default: nil, unique: false, size: nil, index: false)`** | `type` | see [Column options](#column-options) |
| `integer(name, ...)` | `Int32` | same options without `size` |
| `bigint(name, ...)` | `Int64` | |
| `float(name, ...)` | `Float32` | |
| `double(name, ...)` | `Float64` | |
| `real(name, ...)` | `Float64` | |
| `text(name, ..., size: nil)` | `String` | |
| `varchar(name, ..., size: nil)` | `String` | |
| `boolean(name, ...)` | `Bool` | |
| `timestamp(name, ...)` | `Time` | `zone: true` is `timestamptz`. |
| **`timestamptz(name, as: nil, null: false, default: nil, unique: false, index: false, precision: nil)`** | `Time` | A timestamp kept with its time zone: `TIMESTAMPTZ` on PostgreSQL and CockroachDB. MySQL and SQLite have one timestamp type and declare that, so one schema runs on all four. (`timestamp ..., sql_type: :timestamptz` is the strict form: it raises on MySQL and SQLite.) |
| **`time(name, as: nil, null: false, default: nil, unique: false, index: false, precision: nil)`** | written and compared as text (`"09:30:00"`); read as `Time::Span`, the time since midnight (text on SQLite) | A time of day without a date: `TIME`, with `precision:` 0 to 6 fractional digits. See the note under [Column types](#column-types). |
| **`enum_column(name, values: nil, as: nil, null: false, default: nil, unique: false, index: false, check_name: nil, type: nil, array: false)`** | `String` | One of a fixed list of strings: `ENUM('a', 'b')` on MySQL; elsewhere a string column and a check constraint named `chk_<table>_<column>_values` (`check_name:` gives another name). The values are written as escaped literals; an empty list or a value given twice raises `ArgumentError`. `enum` is a Crystal keyword, hence the name. A model reads it as a Crystal enum property: see [Store Enums](../../how-to/models/enums.md). |
| `date(name, ...)` | `Time`, declared `DATE` | In `alter`: `add_column :due_on, CQL::Date, sql_type: :date`; without `sql_type:` it is a timestamp. |
| `json(name, ...)` | `JSON::Any` | |
| `blob(name, ..., size: nil)` | `Slice(UInt8)` | |
| `interval(name, ...)` | `Time::Span` | |
| **`decimal(name, precision = nil, scale = nil, as: nil, null: false, default: nil, unique: false, index: false, comment: nil)`** | decimal text (`"19.99"`); `BigDecimal` in a model with `require "cql/decimal"` | An exact number: `NUMERIC(precision, scale)`, `DECIMAL` on MySQL. See [Store Exact Decimals](../../how-to/models/decimals.md). |
| **`lock_version(name = :version, as: nil, null: false, default: 1, index: false)`** | `Int32` | Marked as a version column (`version_columns`) for optimistic locking. |
| **`timestamps(precision: nil)`** | `Time` | `created_at` and `updated_at`, `NOT NULL`, defaulting to the database's current time. |

<!-- docs-check: setup
schema = AppDB
-->

```crystal
schema.table :posts do
  primary :id, Int64, auto_increment: true # id BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY (PostgreSQL)
  column :user_id, Int64
  column :title, String, default: ""
  column :slug, String, unique: true, index: true # UNIQUE, plus CREATE UNIQUE INDEX idx_posts_slug
  column :body, String, null: true
  integer :views, default: 0
  bigint :bytes, default: 0
  float :ratio, null: true
  double :score, default: 0.0
  real :weight, null: true
  text :summary, null: true
  varchar :code, null: true
  boolean :published, default: false
  timestamp :published_at, null: true
  date :publish_on, null: true
  json :meta, null: true
  blob :cover, null: true
  interval :read_time, null: true
  decimal :price, precision: 10, scale: 2 # price NUMERIC(10, 2) NOT NULL
  lock_version
  timestamps
end
```

### Column options

| Option | Type | Default | SQL |
| :--- | :--- | :--- | :--- |
| `null` | `Bool` | `false` | `false` adds `NOT NULL` |
| `default` | `DB::Any` | `nil` | `DEFAULT <literal>`; strings single-quoted with `'` doubled (on MySQL also `\` doubled and NUL as `\0`), `Bool` as `1`/`0` on SQLite and `TRUE`/`FALSE` elsewhere. On a `Time` column (not `date`), `"CURRENT_TIMESTAMP"` (any case) is the database's current time on every database. A whole current-time call in the dialect's spelling (`datetime('now')` on SQLite, `NOW(3)` on MySQL, `CURRENT_TIMESTAMP` on PostgreSQL) is written unquoted on a `Time` column or on a `created_at`/`updated_at` column of any type; any other string is quoted |
| `unique` | `Bool` | `false` | `UNIQUE`; with `index: true` the index is unique too |
| `index` | `Bool` | `false` | Declares `idx_<t>_<column>` (e.g. `idx_posts_slug`), created by `create!` after the table |
| `as` | `String?` | `nil` | Alias used when the column is selected |
| `size` | `Int32?` | `nil` | `VARCHAR(size)` for a `String` column on PostgreSQL, CockroachDB and MySQL; SQLite's `TEXT` and other types ignore it |
| `collation` | `String` or `Symbol` | none | `COLLATE <name>` after the type of a `String` column (`column`, `text`, `varchar`, `add_column`). PostgreSQL and CockroachDB get the name double-quoted, so write it as the database lists it (`"C"`, `"en-US-x-icu"`); MySQL and SQLite get it bare (`utf8mb4_bin`, `NOCASE`). The name may hold letters, digits, `_`, `.`, `@` and `-`; anything else, or a column that is not a `String`, raises `ArgumentError`. A schema-qualified collation (`pg_catalog."C"`) cannot be written |
| `comment` | `String` | none | Kept with the column: `COMMENT ON COLUMN t.c IS '...'` after the table on PostgreSQL and CockroachDB, `COMMENT '...'` in the definition on MySQL. SQLite has no column comments, so there it stays in the declaration only. On `column`, the typed helpers of the table above (not `primary`, `lock_version` or `timestamps`), `references`, `reference_column`, `add_column` and `add_reference`. An empty comment is no comment: PostgreSQL removes it |
| `precision` | `Int32` | none | Fractional seconds digits of a timestamp, 0 to 6 (`timestamp`, `timestamps`, `column ..., Time`, `add_column`, `add_timestamps`): `TIMESTAMP(p)` on PostgreSQL and CockroachDB (their default keeps 6), `DATETIME(p)` on MySQL (CQL's default is 3), with a current-time default written `NOW(p)` there. SQLite keeps what it is given and the type stays `TIMESTAMP`. Another type or a value outside 0 to 6 raises `ArgumentError`. On a `decimal` it is the number of digits kept in all (1 or more) |
| `array` | `Bool` | `false` | An array of the column's type: `integer :scores, array: true` is `INTEGER[]`. On `column`, the typed helpers (not `enum_column`, `primary` or `lock_version`) and `add_column`. `change_column` keeps it. PostgreSQL and CockroachDB only: MySQL and SQLite raise `CQL::MySqlUnsupportedFeatureError` / `CQL::SQLiteUnsupportedFeatureError` when the table's SQL is built. Declared, read back and dumped; see the note under [Column types](#column-types) for values |
| `generated` | `String` | none | A column the database computes from this expression: `integer :total, generated: "price * quantity"` is `total INTEGER GENERATED ALWAYS AS (price * quantity) STORED` (CockroachDB: `AS (...) STORED`). On `column`, the typed helpers (not `enum_column`, `primary` or `lock_version`) and `add_column`. The expression is trusted SQL, like a check's condition. `default:` beside it raises `ArgumentError`. See [Generated columns](#generated-columns) |
| `stored` | `Bool` | `true` | With `generated:`: `false` computes the value when the column is read (`VIRTUAL`) instead of keeping it in the row. PostgreSQL has stored ones only and raises `CQL::DialectError`; SQLite adds only virtual ones to an existing table and raises `CQL::SQLiteUnsupportedFeatureError` for `add_column ..., generated:` without `stored: false` |
| `zone` | `Bool` | `false` | On `timestamp`, `column ..., Time` and `add_column ..., Time`: the column is a `timestamptz`. Another type raises `ArgumentError` |
| `scale` | `Int32` | none | Digits a `decimal` keeps after the point, 0 to its `precision` (which it needs): `decimal :price, precision: 10, scale: 2` is `NUMERIC(10, 2)`. Without `precision` the column is a bare `NUMERIC` / `DECIMAL`: any size on PostgreSQL and SQLite, `DECIMAL(10, 0)` on MySQL |

```crystal
schema.table :people do
  primary :id, Int64
  varchar :name, size: 80, collation: "C", comment: "as on the passport"
  timestamp :seen_at, null: true, precision: 6
  timestamps precision: 0
end
```

### Column types

| Crystal type | SQLite | PostgreSQL | MySQL | CockroachDB |
| :--- | :--- | :--- | :--- | :--- |
| `Int32` | `INTEGER` | `INTEGER` | `INT` | `INT4` |
| `Int64` | `BIGINT` | `BIGINT` | `BIGINT` | `BIGINT` |
| `UInt32` | `INTEGER UNSIGNED` | `INTEGER` | `INT UNSIGNED` | `BIGINT` |
| `UInt64` | `BIGINT UNSIGNED` | `BIGINT` | `BIGINT UNSIGNED` | `BIGINT` |
| `Float32` | `FLOAT` | `REAL` | `FLOAT` | `REAL` |
| `Float64` | `DOUBLE` | `DOUBLE PRECISION` | `DOUBLE` | `DOUBLE PRECISION` |
| `String` | `TEXT` | `VARCHAR` | `VARCHAR(255)` | `VARCHAR` |
| `Bool` | `BOOLEAN` | `BOOLEAN` | `TINYINT(1)` | `BOOLEAN` |
| `Time` | `TIMESTAMP` | `TIMESTAMP` | `DATETIME(3)` | `TIMESTAMP` |
| `Time` via `date` | `DATE` | `DATE` | `DATE` | `DATE` |
| `Time::Span` | `INTERVAL` | `INTERVAL` | `TIME` | `INTERVAL` |
| `Slice(UInt8)` | `BLOB` | `BYTEA` | `BLOB` | `BYTEA` |
| `decimal` (`CQL::Decimal` in `add_column`) | `NUMERIC(p, s)` | `NUMERIC(p, s)` | `DECIMAL(p, s)` | `NUMERIC(p, s)` |
| `timestamptz`, `zone: true` | `TIMESTAMP` | `TIMESTAMPTZ(p)` | `DATETIME(p)` | `TIMESTAMPTZ(p)` |
| `time` (`CQL::TimeOfDay` in `add_column`) | `TIME` | `TIME(p)` | `TIME(p)` | `TIME(p)` |
| `enum_column` | `TEXT` + `CHECK (c IN (...))` | `VARCHAR` + `CHECK (c IN (...))` | `ENUM(...)` | as PostgreSQL |
| `array: true` | raises | `<type>[]` | raises | `<type>[]` |
| `JSON::Any` | `TEXT` | `JSONB` | `JSON` | `JSONB` |
| auto-increment primary key | `INTEGER PRIMARY KEY AUTOINCREMENT` | `<type> GENERATED ALWAYS AS IDENTITY PRIMARY KEY` | `<type> PRIMARY KEY AUTO_INCREMENT` | as PostgreSQL |
| `timestamps` default | `DEFAULT (datetime('now'))` | `DEFAULT CURRENT_TIMESTAMP` | `DEFAULT NOW(3)` | `DEFAULT CURRENT_TIMESTAMP` |

`CQL::Adapter::Postgres.sql_type(Int64)` returns the mapping.

What the newer types do with values:

- **`time`**: insert and compare with text (`values(opens_at: "09:30:00")`, `where(opens_at: "09:30:00")`); a `Time::Span` is not a value the query builder binds. CQL's PostgreSQL driver and MySQL read the column as `Time::Span`; SQLite gives the text back. A connection of the `pg` shard (crystal-pg) does not decode `TIME`: select it as text there. On MySQL `TIME` is also what `interval` declares, so `schema.database` and the schema dump read a `time` column back as an interval.
- **`enum_column ..., type: :mood`**: a column of an enum type made with `create_enum` (PostgreSQL and
  CockroachDB; MySQL and SQLite raise). `type:` and `values:` exclude each other: with `type:` the type keeps
  the list and the column gets no check. In `schema.alter` it is `add_column :mood, String, enum_type: :mood, null: true`
  (and `remove_column :mood, String, enum_type: :mood`, so a rollback can add it back); `enum_type:` on a
  column that is not a `String` raises `ArgumentError`, as do `size:`, `sql_type:`, `collation:`, `precision:`
  and `zone:` beside it. `array: true` makes it an array of the type (with `type:` only), and `check_name:` belongs to `values:`. `"audit.mood"` names a
  type in another namespace. An existing column becomes one of the type with SQL of your own
  (`execute "ALTER TABLE users ALTER COLUMN mood TYPE mood USING mood::mood"`): `change_column` does not.
  Queries and models read and write it as a `String`.
- **`enum_column`**: an ordinary `String` to queries and models. A value outside the list is refused by the database, not by CQL. In `schema.alter` add the column and its check yourself (`add_column :status, String, null: true` and `add_check "status IN ('draft', 'live')"`): there is no `add_column` form that writes MySQL's `ENUM`. The check names the column, and `rename_column` does not rewrite it: drop and add the check when you rename an enum column. `change_column` does not touch the check either, and on MySQL replaces the `ENUM` type with the one you name.
- **`array: true`**: CQL declares, reads back (`schema.database`) and dumps the column (a `VARCHAR(n)[]` element's size is not read back, as for a plain `VARCHAR(n)`). The query builder and models neither bind nor read `Array(T)` values: write and read such a column with `schema.exec` and SQL array literals (`'{1,2}'`) or through the driver.

### Generated columns

A generated column is computed by the database from the other columns of its row; nothing writes it.

- Rows are read with it like any column: `schema.query.from(:lines).select(:total)`, `where(total: 15)`.
- `insert.values` and `update.set` raise `ArgumentError` for it, before the statement reaches the database (raw SQL that names it is refused by the database).
- `remove_column :total, Int32, generated: "price * quantity"` gives a rollback what it needs to add the column
  back. `change_column` changes the type and leaves the expression as it is.
  `stored: false` without `generated:` raises `ArgumentError`.
- A model maps it with a nilable property (`property total : Int32?`): `save`, `create!(record)` and
  `update!` leave the column out of what they write, also under dirty tracking and an optimistic lock. The record
  holds the computed value once it is read: after `reload!`, a find, or `Model.create!(**attrs)` on a database with
  `RETURNING`.
- `schema.database` reports the expression (`Column#generated`, `stored?`) and the schema dump writes the option
  back, with the expression as the database keeps it (PostgreSQL and MySQL rewrite it).

### Indexes and constraints

| Method | Defaults | SQL |
| :--- | :--- | :--- |
| **`index(columns, unique: false, name: nil, where: nil)`**, `add_index(...)` | name `idx_<t>_<columns>` | `CREATE [UNIQUE] INDEX IF NOT EXISTS ...` after the table (no `IF NOT EXISTS` on MySQL). The same name again replaces the earlier index; a name over 63 characters raises `ArgumentError`. `where:` and expressions: see [Index options](#index-options). |
| **`unique(columns, name: nil)`** | unnamed | `CONSTRAINT <name> UNIQUE (...)` |
| **`check(condition : String, name: nil)`** | unnamed | `CONSTRAINT <name> CHECK (...)`; the condition is written into the statement as it is, so it must be trusted SQL; raises `CQL::MySqlUnsupportedFeatureError` on MySQL |
| **`foreign_key(columns : Array(Symbol), references:, references_columns: nil, name: nil, on_delete: :no_action, on_update: :no_action, deferrable: nil)`** | `references_columns` defaults to the referenced table's primary key (`:id` if that table is not declared) | `FOREIGN KEY (...) REFERENCES t (...) ON DELETE ... ON UPDATE ...`; unnamed unless `name:` (MySQL names it `fk_<t>_<columns>`); PostgreSQL omits `NO ACTION` clauses. `deferrable:` is under [Constraint options](#constraint-options) |
| `foreign_key(column : Symbol, references:, ...)` | | single-column form |
| **`references(name, to: nil, column: nil, type: Int64, null: false, index: true, foreign_key: true, on_delete: :no_action, on_update: :no_action, deferrable: nil)`** | column `<name>_id`, table the plural of `name` | The column, its index and its foreign key in one line: `references :post, on_delete: :cascade`. The key is named `fk_<table>_<column>`, the name `add_reference` gives it and `remove_reference` drops; when that is not a plain identifier of at most 63 characters, the database names the key |
| **`references(name, polymorphic: true, type: Int64, null: false, index: true)`** | columns `<name>_id` and `<name>_type` | A reference to a row of any table: the id, a string column for the table or model it belongs to, and one index on `(<name>_type, <name>_id)`. No foreign key, so `to:`, `column:`, `on_delete:`, `on_update:` and `deferrable:` do not compile with it, and `foreign_key: true` raises `ArgumentError`. The index is named `idx_<t>_<name>_type_<name>_id`; when that is longer than 63 characters, pass `index: false` and declare the index with a `name:`. `polymorphic_reference(id_column, type_column, ...)` is the same with both names written out. Models have no polymorphic association yet: read and write the two columns yourself |
| `reference_column(column, references:, ...)` | | The same with both names written out, and the form to call on a table object (`table.reference_column :post_id, references: :posts`) |

`columns` is one `Symbol` or an `Array(Symbol)` (`index :email`, `unique [:a, :b]`), and for an index also a `String` expression; a `name:` is a `String` or a `Symbol`. `unique_constraint` and `check_constraint` are the earlier names of `unique` and `check`: they still work and are [deprecated](#deprecated-names).

`references`, `add_reference` and `create_join_table` derive names only where regular English decides them: `references :user` is `user_id` to `users`, `:category` gives `categories`, `:box` gives `boxes`, and `create_join_table :posts, :tags` gives `post_id` and `tag_id`. A word the rules could get wrong does not compile, and the error names the argument to write instead, because a wrong guess would create a wrongly named column without any error: `references :person, to: :people`, `create_join_table :courses, :people, columns: {:course_id, :person_id}` (a plural in `-ses`, `-ies`, `-ches` and the like has two possible singulars). The names are derived when the program is compiled, so they are literal symbols, `to:` and `column:` are keyword arguments only (a second positional name does not compile), and the macros work inside a table, `schema.alter` or migration block; on a table object, call `reference_column`.

The key column is `Int64` unless `type:` says otherwise: give the type of the referenced primary key (`references :user, type: Int32` for a table declared with a bare `primary`), since it is not read from the other table. `references` takes no `unique:` or `default:`; declare the column, index and `foreign_key` separately for those.

`on_delete` / `on_update`: `:cascade`, `:restrict`, `:set_null`, `:no_action`. `references_columns` takes a `Symbol` or an `Array(Symbol)`.

```crystal
schema.table :comments do
  primary :id, Int64, auto_increment: true
  column :post_id, Int64
  column :user_id, Int64, null: true
  column :rating, Int32, default: 0
  foreign_key [:post_id], references: :posts, on_delete: :cascade
  foreign_key :user_id, references: :users, references_columns: :id, name: "fk_comments_user", on_delete: :set_null
  unique [:post_id, :user_id], name: "uq_comment_author"
  check "rating >= 0", name: "chk_rating"
  index [:post_id, :rating], name: "idx_comments_post_rating"
  index :rating
end
```

### Comments

A table and each of its columns can carry a comment that the database keeps and its tools show.

```crystal
schema.table :posts, comment: "One row per published post" do
  primary :id, Int64
  varchar :status, size: 20, comment: "draft or live"
end

schema.alter :posts do
  change_table_comment "One row per post, drafts included", from: "One row per published post"
  change_comment :status, "draft, live or archived", from: "draft or live"
end
```

| Call | Where | Behavior |
| :--- | :--- | :--- |
| `comment:` on `schema.table` and `create_table`, **`table_comment(text)`** | table block | The table's comment: `COMMENT ON TABLE <t> IS '...'` after `CREATE TABLE` on PostgreSQL and CockroachDB, `COMMENT='...'` at the end of `CREATE TABLE` on MySQL. `table_comment` inside the block replaces a `comment:` argument |
| `comment:` on a column | table block, `add_column` | See [Column options](#column-options) |
| `change_table_comment`, `change_comment` | [`schema.alter`](#schemaalter), `change_table`; table first in a migration: `change_comment :posts, :status, "..."` | Change a comment later; `nil` removes it |

SQLite keeps no comments: the statements are left out and the comments stay in the declarations
(`table.table_comment`, `column.comment`; a column named `table_comment` is reached with `table.fetch_column(:table_comment)`). The comment text is written as an escaped literal. Read comments back with
[`schema.database`](database-introspection.md) (`table(:posts).comment`, `columns(:posts)`); the
[schema dump](../../how-to/migrations/schema-dump-and-validation.md) writes them.

### Table methods

| Method | Returns | Behavior |
| :--- | :--- | :--- |
| `create!` | | Runs `create_statements`. |
| `drop!` | | `DROP TABLE IF EXISTS <t>` |
| `truncate!` | | `TRUNCATE TABLE <t>`; `DELETE FROM <t>` on SQLite |
| `create_sql` | `String` | `CREATE TABLE IF NOT EXISTS <t> (...)` |
| `create_index_sqls` | `Array(String)` | One `CREATE INDEX` per declared index |
| `create_statements` | `Array(String)` | `create_sql` followed by `create_index_sqls` and, on PostgreSQL and CockroachDB, `COMMENT ON TABLE` for a commented table and one `COMMENT ON COLUMN` per commented column. `create_sql` and `create_index_sqls` run by hand leave those comments out |
| `drop_sql`, `truncate_sql` | `String` | The SQL of `drop!` / `truncate!` |
| `columns`, `indexes`, `foreign_keys`, `unique_constraints`, `check_constraints` | collections | What the block declared |
| `primary_key` | `BaseColumn?` | The key column declared with `primary`; nil for a table without one or with a composite key |
| `composite_primary_key` | `Array(Symbol)?` | The columns declared with `primary_key [...]`, in key order |
| `table_comment` | `String?` | The [table's comment](#comments); nil when it has none |
| `version_columns` | `Array(BaseColumn)` | Columns declared with `lock_version` |
| `<column>` | `BaseColumn` | A declared column by name (`schema.users.email`) |

```crystal
AppDB.users.create_sql
# => "CREATE TABLE IF NOT EXISTS users (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT NOT NULL, ...)" (SQLite)
```

## `schema.alter`

Methods of `CQL::AlterTable`, available inside `schema.alter :name do ... end`. Statements run in order, in `ddl_transaction`. On SQLite and PostgreSQL, a rollback of that transaction or of an enclosing `schema.transaction` also restores the table's declared name and columns; a transaction you opened yourself and passed in with `schema.transaction(tx)` does not. MySQL and CockroachDB, whose DDL is not transactional, restore nothing.

| Method | Defaults | Notes |
| :--- | :--- | :--- |
| **`add_column(name, type, as: nil, null: true, default: nil, unique: false, size: nil, index: false, collation: nil, comment: nil, precision: nil, enum_type: nil, generated: nil, stored: true)`** | `null: true` | The same column definition as `CREATE TABLE`: `default` emits `DEFAULT`, which fills existing rows, and `size`, `collation`, `comment` and `precision` follow [Column options](#column-options). On PostgreSQL and CockroachDB a comment is a second statement, `COMMENT ON COLUMN`. `index: true` then runs `CREATE INDEX idx_<t>_<column>`. On SQLite, a `"CURRENT_TIMESTAMP"` default on a `Time` column raises `CQL::SQLiteUnsupportedFeatureError` (SQLite takes it only on an empty table): add the column without a default and backfill it with `exec`, or rebuild the table. |
| **`remove_column(name)`**, **`remove_column(name, type, ...)`** | | Emits `DROP COLUMN` whether or not the schema declares the column; the name must be an identifier. The second form takes `add_column`'s arguments and says what the column was, for the [inverse](#inverses); with `index: true` it drops `idx_<t>_<column>` first |
| **`rename_column(old, new)`** | | Raises `CQL::Error` for an undeclared column. MySQL's `CHANGE` restates the column's `DEFAULT`, `NOT NULL` and a primary key's `AUTO_INCREMENT`, never `UNIQUE` or `PRIMARY KEY` (its indexes stay) |
| **`change_column(name, type)`**, **`change_column(name, type, from: Type)`** | | `from:` is the type the column had, for the [inverse](#inverses) (with `from_size:` and `from_sql_type:` when it had a size or a verbatim type). Raises `CQL::SQLiteUnsupportedFeatureError` on SQLite. The declaration keeps the column's `null`, `default`, `unique` and `index`, and a primary key stays the primary key; its `size` starts over and its `as:` alias is dropped. A column the schema does not declare is declared nullable. MySQL's `MODIFY COLUMN` restates what `CHANGE` does |
| **`rename_table(new_name)`** | | Statements before it in the block use the old name, statements after it the new one |
| **`add_index(columns, unique: false, name: nil, where: nil, concurrently: false)`** | name `idx_<t>_<columns>`, as in a table block | One `Symbol`, a `String` expression, or an `Array` of them. No `IF NOT EXISTS`. The index is created in the database, not added to the table's declared `indexes`. See [Index options](#index-options) |
| **`remove_index(columns, unique: false, name: nil, where: nil, concurrently: false)`**, **`remove_index(name: ..., concurrently: false)`** | | Drops `idx_<t>_<columns>`, the name `add_index` and `index` derive, or the index named. `remove_index :email` means the index on the column `email`, never an index named `email`. `unique:` and `where:` are not sent: they say what the [inverse](#inverses) creates |
| **`add_foreign_key(columns, references:, references_columns: nil, name: nil, on_delete: :no_action, on_update: :no_action, deferrable: nil, validate: true)`** | `references_columns` defaults to the referenced table's primary key, name `fk_<t>_<columns>` | `foreign_key(...)` is the same method. Raises `CQL::SQLiteUnsupportedFeatureError` on SQLite. `deferrable:` and `validate:` are under [Constraint options](#constraint-options) |
| **`remove_foreign_key(name)`**, **`remove_foreign_key(name = nil, columns:, references:, ...)`** | | The second form takes `add_foreign_key`'s arguments, for the [inverse](#inverses), and without a name drops `fk_<t>_<columns>`. Raises `CQL::SQLiteUnsupportedFeatureError` on SQLite. On MySQL the index MySQL made for the key when it was added stays after the key is dropped, so rolling back `add_foreign_key` there leaves that index (named after the key); drop it with `remove_index name:` if you do not want it |
| **`add_reference(name, to: nil, column: nil, type: Int64, null: true, index: true, foreign_key: true, on_delete: :no_action, on_update: :no_action, deferrable: nil)`** | column `<name>_id`, table the plural of `name`, `null: true` as for `add_column` | `add_column`, `add_index` and `add_foreign_key` in one line. SQLite cannot add the foreign key and raises: pass `foreign_key: false` there. `add_reference_column(column, references:, ...)` is the same with both names written out |
| **`remove_reference(name, ...)`** | the arguments of `add_reference` | Drops the foreign key (`fk_<t>_<column>`), the index, then the column. The arguments are not compared with the database: they say what the [inverse](#inverses) adds back, so repeat what `add_reference` was given. A key under another name is not found: one the database named itself (a plain `foreign_key` without `name:` in a table block on PostgreSQL, a table created from a [dumped schema file](../../how-to/migrations/schema-dump-and-validation.md), which writes keys without their names), or one created before the table was renamed (it keeps `fk_<old table>_<column>`). For those, drop it with `remove_foreign_key "<its name>"` and pass `foreign_key: false`. SQLite cannot drop a foreign key and raises: pass `foreign_key: false` there, which works for a reference added without one (SQLite also refuses to drop a column that a foreign key declared in the table block uses). The declaration forgets the column together with the declared indexes, foreign keys and unique constraints that name it (as PostgreSQL drops them; MySQL keeps a multi-column index on its remaining columns), and a rollback of the removal declares only the column again. `remove_reference_column(column, references:, ...)` is the same with both names written out |
| **`add_reference(name, polymorphic: true, type: Int64, null: true, index: true)`**, **`remove_reference(name, polymorphic: true, ...)`** | columns `<name>_id` and `<name>_type` | Adds or removes the two columns of a polymorphic reference and the index on `(<name>_type, <name>_id)`. No foreign key, so it also runs on SQLite. `add_polymorphic_reference(id_column, type_column, ...)` and `remove_polymorphic_reference(id_column, type_column, ...)` are the same with both column names written out |
| **`add_timestamps(null: false, precision: nil)`** | | Adds `created_at` and `updated_at` with the current time as default, as `timestamps` in a table block. Raises on SQLite, which cannot add such a column to an existing table: add the columns nullable and fill them |
| **`remove_timestamps(null: false, precision: nil)`** | | Drops `updated_at` and `created_at`. `null:` and `precision:` say what they were, for the [inverse](#inverses), which is `add_timestamps` (so rolling it back raises on SQLite) |
| **`add_check(condition, name: nil, validate: true)`** | name `chk_<t>_<8 hex digits>`, derived from the condition | The condition is written into the statement as it is, so it must be trusted SQL. Raises on SQLite and on MySQL (`CQL::MySqlUnsupportedFeatureError`, as `check` in a table block does) |
| **`remove_check(condition, name: nil)`**, **`remove_check(name: ...)`** | | Drops the name `add_check` derives for the same condition, or the constraint named. A check declared without a name in a table block was named by the database: drop it by `name:` (the condition form raises `CQL::Error` for it) |
| **`validate_foreign_key(name)`**, **`validate_foreign_key(columns: ...)`** | | `VALIDATE CONSTRAINT`: checks the rows of a key added with `validate: false`. The second form takes the name `add_foreign_key` derives, `fk_<t>_<columns>`. PostgreSQL and CockroachDB; raises on MySQL and SQLite. See [Constraint options](#constraint-options) |
| **`validate_check(condition)`**, **`validate_check(name: ...)`** | | The same for a check added with `validate: false`: the one `add_check` named for the condition, or the one named |
| **`add_exclusion(definition, name: nil)`** | name `excl_<t>_<8 hex digits>`, derived from the definition | `ADD CONSTRAINT <name> EXCLUDE <definition>`: no two rows may match on every listed element. The definition is what follows `EXCLUDE` and is written into the statement as it is, so it must be trusted SQL. PostgreSQL only: CockroachDB raises `CQL::DialectError`, MySQL and SQLite their unsupported-feature errors. Not recorded in the table's declaration |
| **`remove_exclusion(definition, name: nil)`**, **`remove_exclusion(name: ...)`** | | Drops the name `add_exclusion` derives for the same definition, or the constraint named. The definition is what the [inverse](#inverses) adds back |
| **`add_unique(columns, name: nil)`** | name `uq_<t>_<columns>` | Raises on SQLite: use `add_index ..., unique: true` there |
| **`remove_unique(columns, name: nil)`**, **`remove_unique(name: ...)`** | | Drops `uq_<t>_<columns>` or the constraint named (`DROP INDEX` on MySQL; `DROP INDEX <t>@<name> CASCADE` on CockroachDB, which then also drops a foreign key that relies on the constraint, where PostgreSQL refuses: drop such a key first). A unique constraint declared without a name in a table block is dropped by `name:` |
| **`change_default(column, to:)`**, **`change_default(column, from:, to:)`** | | `to: nil` drops the default. `from:` is the default the column had (`nil` for none), for the [inverse](#inverses). Existing rows keep their values. `"CURRENT_TIMESTAMP"` on a `Time` column is the database's current time. Raises on SQLite |
| **`change_null(column, null, default: nil)`** | | `false` refuses NULL, `true` allows it. With `default:`, rows holding NULL get that value first (`UPDATE ... WHERE <column> IS NULL`, the value written as an escaped literal; `"CURRENT_TIMESTAMP"` on a `Time` column is the current time; a `Bytes` or non-finite float raises `ArgumentError`). `true` with a `default:` raises `ArgumentError`. MySQL restates the column with `MODIFY COLUMN`, which resets what CQL does not model (see the warning below). Raises on SQLite |
| **`change_comment(column, comment)`**, **`change_comment(column, comment, from:)`** | | Sets the column's comment; `nil` removes it. `from:` is the comment it had (`nil` for none), for the [inverse](#inverses). `COMMENT ON COLUMN` on PostgreSQL and CockroachDB; MySQL restates the column (`MODIFY COLUMN`), so the column must be declared as the database has it; SQLite runs nothing and only the declaration changes. Raises `CQL::Error` for a column the schema does not declare. |
| **`change_table_comment(comment)`**, **`change_table_comment(comment, from:)`** | | Sets the [table's comment](#comments); `nil` removes it. `from:` as above. `COMMENT ON TABLE` on PostgreSQL and CockroachDB, `ALTER TABLE <t> COMMENT = '...'` on MySQL (an empty comment is none there); SQLite runs nothing. |
| **`rename_index(old_name, new_name)`** | | The old name may carry its schema (`"app.idx_users_phone"`); the new one is a plain name. Raises on SQLite: `remove_index`, then `add_index` |

### Constraint options

```crystal
schema.table :bookings do
  primary :id, Int64
  references :room, deferrable: :deferred # checked at commit
end

schema.alter :bookings do
  add_foreign_key :guest_id, references: :guests, validate: false # existing rows are not checked
  add_check "seats > 0", validate: false
  add_exclusion "USING gist (room_id WITH =, during WITH &&)", name: :no_double_booking
end

schema.alter :bookings do
  validate_foreign_key columns: :guest_id # checks the rows, in a statement of its own
  validate_check "seats > 0"
end
```

| Option | On | Behavior |
| :--- | :--- | :--- |
| `deferrable: :deferred` | `foreign_key`, `references`, `add_foreign_key`, `add_reference`, and the reversible `remove_foreign_key` / `remove_reference` | `DEFERRABLE INITIALLY DEFERRED`: the key is checked when the transaction commits, so rows may be written in any order |
| `deferrable: :immediate` | the same | `DEFERRABLE INITIALLY IMMEDIATE`: checked at each statement unless a transaction says `SET CONSTRAINTS ... DEFERRED`. Any other value raises `ArgumentError` |
| `validate: false` | `add_foreign_key`, `add_check` | `NOT VALID`: the constraint applies to new and changed rows at once and the rows the table holds are not checked, so adding it does not scan the table. `validate_foreign_key` / `validate_check` check them later |

`deferrable:` works on PostgreSQL and, in a table block, on SQLite; MySQL (`CQL::MySqlUnsupportedFeatureError`) and
CockroachDB (`CQL::DialectError`) check a key at each statement and raise. `validate: false` and the `validate_*`
verbs work on PostgreSQL and CockroachDB and raise on MySQL and SQLite. Rolling back `validate_*` does nothing: the
constraint stays, validated. A check added with `validate: false` is in the table's declaration like any other.

{% hint style="info" %}
Adding a constraint `NOT VALID` and validating it later keeps the table writable only when the two run in separate
transactions: put `validate_foreign_key` / `validate_check` in a migration of its own. Each migration, and each
`schema.alter` call made outside `schema.transaction`, commits by itself. In one `change` the lock taken by the
`ADD CONSTRAINT` is held until the migration commits. On CockroachDB `NOT VALID` and `VALIDATE CONSTRAINT` are
generated SQL that has not been run against a CockroachDB server.
{% endhint %}

`deferrable:` on a reference declared with `foreign_key: false` raises `ArgumentError`: there is no key to defer.
`validate_foreign_key columns:` looks for `fk_<t>_<columns>`: a key added under a `name:` of its own, or one whose
derived name is longer than 63 characters, is validated by that name. The inverse of the reversible
`remove_foreign_key` adds the key back validated, whatever it was. The `gist` example above compares an integer with
`=`, which needs PostgreSQL's `btree_gist` extension (`CREATE EXTENSION btree_gist`).

### Index options

| Option | Effect | Where |
| :--- | :--- | :--- |
| `where: "deleted_at IS NULL"` | A partial index: `CREATE INDEX ... WHERE deleted_at IS NULL` | SQLite, PostgreSQL, CockroachDB. MySQL has none and raises `CQL::MySqlUnsupportedFeatureError` |
| a `String` key: `index "lower(email)", name: "idx_users_lower_email"` | An index on an expression, alone or beside columns (`index [:tenant_id, "lower(email)"], name: ...`). A name is required | All four; MySQL writes the expression as a functional key part, `(lower(email))` (MySQL 8.0.13 and later) |
| `concurrently: true` (`add_index` and `remove_index` in `schema.alter`) | `CREATE INDEX CONCURRENTLY` / `DROP INDEX CONCURRENTLY IF EXISTS`: writes to the table go on while the index is built | PostgreSQL. SQLite, MySQL and CockroachDB build the plain statement (CockroachDB builds every index online) |

```crystal
class AddLiveEmailIndex < CQL::Migration(20260301)
  disable_ddl_transaction!

  def change
    add_index :users, :email, unique: true, where: "deleted_at IS NULL", concurrently: true
  end
end
```

The condition and the expression are SQL written as given, like a `check` condition: never build them from user input.
An empty one, or an expression without a name, raises `ArgumentError`. PostgreSQL refuses a concurrent build inside a
transaction, so a `schema.alter` block that holds one runs its statements without a transaction, and raises
`CQL::DialectError` before sending anything when one is open: in a migration add `disable_ddl_transaction!`, elsewhere
call it outside `schema.transaction`. (Rolling back a `change` checks this when the inverse runs, after the inverses of
later steps.) A concurrent build that fails leaves an invalid index behind: drop it
(`remove_index ..., concurrently: true`) before trying again. When a statement after the first of such a block fails,
the earlier ones stay and so does the whole block's effect on the declaration, which then says more than the database
holds: give a concurrent index a block of its own.

Write an expression that is not a function call in parentheses of its own (`index "(price + tax)", name: ...`), as
PostgreSQL and SQLite require. A partial index derives the same name as a full one on the same columns
(`idx_<t>_<columns>`): give one of the two a `name:`, or the second replaces the first in the declaration and collides
in the database.

`schema.alter` evaluates its block before it opens the transaction, so a block that raises opens none. Anything else
the block does (an `execute` or `schema.exec` inside it) therefore runs before the block's DDL and outside its
savepoint: put such statements before or after the block.

`add_check`, `add_unique`, `change_default`, `change_null` and `rename_index` also update the table's declaration (`check_constraints`, `unique_constraints`, the column, `indexes`); `change_default` and `change_null` raise `CQL::Error` for a column the schema does not declare. SQLite changes none of these in place: it raises `CQL::SQLiteUnsupportedFeatureError`, whose message describes rebuilding the table. When a statement of the block is refused before anything runs, the declaration is put back on every dialect. The CockroachDB statements are PostgreSQL's and have not been run against a CockroachDB server: older versions drop a unique constraint only with `DROP INDEX ... CASCADE`.

A decimal column names `CQL::Decimal` as its type and takes `precision:` and `scale:` (the one `add_column` form with `scale:`): `add_column :price, CQL::Decimal, precision: 10, scale: 2, null: false, default: "0"`, undone by `remove_column :price, CQL::Decimal, precision: 10, scale: 2, null: false, default: "0"`. With `require "cql/decimal"` the type can be written `BigDecimal`. `change_column` does not turn a column into a decimal.

`add_column` defaults to `null: true` while `column` in a table block defaults to `null: false`. Write `null:` on every `add_column`: its default becomes `false` in the next major version.

### Inverses

Every change in a `schema.alter` block knows the change that undoes it, when it was told enough. `CQL::AlterTable#inverse_statements(generator)` returns the SQL that undoes a block, last change first. A migration's `change` runs it when it is rolled back (see [Migration verbs](#migration-verbs)); `schema.alter` itself never does, `up` and `down` behave as before, and asking for it does not change the table's declaration.

```crystal
alter = CQL::AlterTable.new(schema.users, schema)
alter.add_column :phone, String, null: true
alter.rename_column :name, :full_name
alter.inverse_statements(schema.new_generator)
# => ["ALTER TABLE users RENAME COLUMN full_name TO name", "ALTER TABLE users DROP COLUMN phone"]
```

| Change | Undone by | Reversible when |
| :--- | :--- | :--- |
| `add_column` | `remove_column` (its `index: true` index first) | always |
| `remove_column :age, Int32, null: true` | `add_column` with the same arguments | the type is given |
| `rename_column`, `rename_table`, `rename_index` | the same rename, names swapped | always |
| `change_column :age, Int64, from: Int32` | `change_column` back to `from:` | `from:` is given |
| `add_index` | `remove_index` (`CONCURRENTLY` when the index was built so) | always |
| `remove_index :email` (with `unique:`, `name:`, `where:`, `concurrently:`) | `add_index` with the same options | the columns are given |
| `add_foreign_key` | `remove_foreign_key` | always |
| `remove_foreign_key columns: :team_id, references: :teams` | `add_foreign_key` | `columns:` and `references:` are given |
| `add_check`, `add_unique` | `remove_check`, `remove_unique` | always |
| `remove_check "price > 0"`, `remove_unique [:a, :b]` (with `name:`) | `add_check`, `add_unique` | the condition or the columns are given |
| `add_exclusion` | `remove_exclusion` | always |
| `remove_exclusion "USING gist (...)"` (with `name:`) | `add_exclusion` | the definition is given |
| `validate_foreign_key`, `validate_check` | nothing: the constraint stays, validated | always |
| `change_default :status, from: nil, to: "draft"` | `change_default` back to `from:` | `from:` is given |
| `change_comment :status, "draft or live", from: nil`, `change_table_comment "posts", from: nil` | the same call back to `from:` | `from:` is given |
| `change_null :bio, true` | `change_null :bio, false` | always; rows filled by `default:` keep the value. The inverse is the opposite call whatever the column was, so do not write a `change_null` that changes nothing |

A change that was not told enough raises `CQL::IrreversibleMigration` (a `CQL::MigrationError`) when its inverse is asked for, and the message names the argument to add, for example `Migration error: remove_column :age cannot be reversed: give the column's type and options, as in remove_column :age, String, null: true`. The arguments that describe what is removed (`remove_column`'s type, `from:`, a removed index's `unique:`) are not compared with the database: they are what the inverse writes. An inverse runs the same statement its verb does, so it fails where that verb does: going back from `Int64` to `Int32` fails on values that do not fit, and `change_null ..., false` on rows holding NULL. An index removed under a schema-qualified `name:` cannot be created again by its inverse (`add_index` takes a plain name, and raises `ArgumentError`). A custom `Expression::AlterAction` must implement `inverse` (return `nil` when there is nothing to undo).

### Deprecated names

The verbs are the same in a table block and in `schema.alter`, in pairs (`add_`/`remove_`). The earlier names still work and warn at compile time; they go in the next major version.

| Earlier name | Use |
| :--- | :--- |
| `create_index :idx_users_email, [:email], unique: true` | `add_index :email, unique: true` (add `name:` to keep a name that is not `idx_<t>_<columns>`) |
| `drop_index :idx_users_email` | `remove_index :email`, or `remove_index name: "idx_users_email"` |
| `drop_column :bio` | `remove_column :bio` |
| `drop_foreign_key :fk_users_team_id` | `remove_foreign_key :fk_users_team_id` |
| `unique_constraint [:a, :b]` | `unique [:a, :b]` |
| `check_constraint "price > 0"` | `check "price > 0"` |

{% hint style="warning" %}
MySQL's `CHANGE` and `MODIFY COLUMN` still reset what CQL does not model: `COMMENT`, character set and collation, `ON UPDATE CURRENT_TIMESTAMP` and generated columns. The restated `NOT NULL` fails over existing `NULL` rows in strict mode and turns them into the type's zero value otherwise, so backfill them first; the declared `default` must be valid for the new type.
{% endhint %}

```crystal
# PostgreSQL. On SQLite, change_column, foreign_key and remove_foreign_key raise.
schema.alter :users do
  add_column :phone, String, null: true
  add_column :age, Int32, null: true
  rename_column :name, :full_name
  change_column :age, Int64
  add_index :phone, unique: true
  add_foreign_key :team_id, references: :teams, on_delete: :cascade
  remove_foreign_key :fk_users_team_id
  remove_index :phone
  remove_column :phone
end

schema.alter :users do
  add_column :level, Int32, default: 1, null: false, index: true # existing rows get 1
  rename_table :members                                          # later statements use members
end
```

<details>
<summary>The SQL each statement emits, per dialect</summary>

| Method | SQLite | PostgreSQL / CockroachDB | MySQL |
| :--- | :--- | :--- | :--- |
| `add_column :phone, String` | `ALTER TABLE users ADD COLUMN phone TEXT` | `... ADD COLUMN phone VARCHAR` | `... ADD COLUMN phone VARCHAR(255)` |
| `add_column :age, Int32, null: false, unique: true` | `... ADD COLUMN age INTEGER NOT NULL UNIQUE` | `... age INTEGER NOT NULL UNIQUE` (`INT4` on CockroachDB) | `... age INT NOT NULL UNIQUE` |
| `add_column :level, Int32, default: 1, null: false, index: true` | `... ADD COLUMN level INTEGER DEFAULT 1 NOT NULL`, then `CREATE INDEX idx_users_level ON users (level)` | `... level INTEGER DEFAULT 1 NOT NULL` (`INT4` on CockroachDB), same index | `... level INT DEFAULT 1 NOT NULL`, same index |
| `add_column :code, String, size: 12` | `... ADD COLUMN code TEXT` | `... code VARCHAR(12)` | `... code VARCHAR(12)` |
| `remove_column :bio` | `... DROP COLUMN bio` (SQLite 3.35+) | `... DROP COLUMN bio` | `... DROP COLUMN bio` |
| `rename_column :nick, :handle` | `... RENAME COLUMN nick TO handle` | same | `... CHANGE nick handle VARCHAR(255) NOT NULL` (`VARCHAR(n)` for a sized column, `DEFAULT` when declared, `AUTO_INCREMENT` on such a key) |
| `change_column :score, Int64` | raises | `... ALTER COLUMN score TYPE BIGINT` | `... MODIFY COLUMN score BIGINT NOT NULL` (`DEFAULT` when declared, `AUTO_INCREMENT` on such a key) |
| `add_index :phone, unique: true` | `CREATE UNIQUE INDEX idx_users_phone ON users (phone)` | same | same |
| `remove_index :phone` | `DROP INDEX IF EXISTS idx_users_phone` | same | `DROP INDEX idx_users_phone ON users` |
| `add_foreign_key :team_id, references: :teams` | raises | `... ADD CONSTRAINT fk_users_team_id FOREIGN KEY (team_id) REFERENCES teams (id) ON DELETE NO ACTION ON UPDATE NO ACTION` | same |
| `remove_foreign_key :fk_users_team_id` | raises | `... DROP CONSTRAINT fk_users_team_id` | `... DROP FOREIGN KEY fk_users_team_id` |
| `add_foreign_key :team_id, references: :teams, deferrable: :deferred, validate: false` | raises | the statement above, then ` DEFERRABLE INITIALLY DEFERRED NOT VALID` | raises |
| `validate_foreign_key columns: :team_id` | raises | `... VALIDATE CONSTRAINT fk_users_team_id` | raises |
| `add_exclusion "USING gist (team_id WITH =, during WITH &&)", name: :one_shift` | raises | `... ADD CONSTRAINT one_shift EXCLUDE USING gist (team_id WITH =, during WITH &&)` | raises |
| `add_check "age >= 0", name: :age_positive` | raises | `... ADD CONSTRAINT age_positive CHECK (age >= 0)` | raises |
| `remove_check name: :age_positive` | raises | `... DROP CONSTRAINT age_positive` | raises |
| `add_unique [:team_id, :phone]` | raises | `... ADD CONSTRAINT uq_users_team_id_phone UNIQUE (team_id, phone)` | same |
| `remove_unique [:team_id, :phone]` | raises | `... DROP CONSTRAINT uq_users_team_id_phone` | `... DROP INDEX uq_users_team_id_phone` |
| `change_default :level, to: 2` | raises | `... ALTER COLUMN level SET DEFAULT 2` | same |
| `change_default :level, to: nil` | raises | `... ALTER COLUMN level DROP DEFAULT` | same |
| `change_null :phone, false, default: ""` | raises | `UPDATE users SET phone = '' WHERE phone IS NULL`, then `... ALTER COLUMN phone SET NOT NULL` | the same `UPDATE`, then `... MODIFY COLUMN phone VARCHAR(255) NOT NULL` |
| `change_comment :phone, "with country code"` | nothing | `COMMENT ON COLUMN users.phone IS 'with country code'` | `ALTER TABLE users MODIFY COLUMN phone VARCHAR(255) COMMENT 'with country code'` |
| `change_table_comment "one row per member"` | nothing | `COMMENT ON TABLE users IS 'one row per member'` | `ALTER TABLE users COMMENT = 'one row per member'` |
| `rename_index :idx_users_phone, :users_by_phone` | raises | `ALTER INDEX idx_users_phone RENAME TO users_by_phone` | `ALTER TABLE users RENAME INDEX idx_users_phone TO users_by_phone` |
| `rename_table :members` | `ALTER TABLE users RENAME TO members` | same | `RENAME TABLE users TO members` |

</details>

## `Migrator`

```crystal
config = CQL::MigratorConfig.new(schema_file_path: "src/schemas/app_schema.cr", auto_sync: true)
migrator = AppDB.migrator(config)

migrator.up                         # apply every pending migration
migrator.pending_migrations         # => [] of CQL::BaseMigration.class
migrator.applied_migrations.size    # => 1
migrator.rollback                   # revert the newest applied migration
migrator.up_to(20250125001401_i64)  # apply the pending ones up to and including this version
```

| Method | Behavior |
| :--- | :--- |
| `schema.migrator`, `schema.migrator(config)`, `CQL::Migrator.new(schema, config = MigratorConfig.new)` | Builds the migrator and creates the migrations table (`ddl_transaction`). Writes no schema file. |
| **`up(steps = all)`** | Applies the `steps` oldest pending migrations, in version order, in one `ddl_transaction` (one per run of migrations between those with `disable_ddl_transaction!`, which run alone); then rewrites the schema file (`auto_sync`) and prints the applied list. A run that fails after a batch committed leaves the file as it was until the next `up`. Raises `CQL::Migrator::Error` when, while it waited for the migration lock, another migrator rolled back a migration older than the ones it picked. |
| **`down(steps = all)`** | Reverts the `steps` newest applied migrations, highest version first, in one `ddl_transaction`; then rewrites the schema file and prints what was rolled back. |
| **`rollback(steps = 1)`** | `down(steps)`. |
| `redo` | Rolls back the newest applied migration and applies that one again; other pending migrations stay pending. |
| `up_to(version : Int64)` | Applies every pending migration up to and including `version`. `CQL::Migrator::Error` ("No migration with version ...") when no migration has `version`. |
| `down_to(version : Int64)` | Reverts every applied migration newer than `version`, which stays applied. Raises like `up_to` for an unknown version. |
| `pending_migrations` | `Array(BaseMigration.class)` in version order. |
| `applied_migrations` | `Array(CQL::MigrationRecord)` (`id`, `name`, `version`). |
| `last` | The newest applied migration class, or `nil`. |
| `status` | `Array(CQL::Migrator::Status)`, oldest first: one row per loaded migration (`applied?` or `pending?`) and one per ledger row whose class is not loaded (`missing?`, named as the ledger recorded it). A row has `version`, `name`, `state` and `shard` (on a sharded schema each shard lists its rows, and `up`, `down`, `redo`, `pending_migrations` and the pending checks run on every shard; `applied_migrations`, `last` and the schema-file methods read one shard; nil otherwise); the ledger does not record when a migration ran. One read of the ledger. With a `namespace_prefix`, only that namespace's classes and rows are listed. Raises `CQL::Migrator::Error` when two loaded migrations share a version, like `pending_migrations`. |
| `pending?` | `Bool`: whether a loaded migration is not applied. One read of the ledger. A ledger row whose class is not loaded does not count; two loaded migrations with one version raise `CQL::Migrator::Error`, as for `pending_migrations`. |
| `check_pending!` | Raises `CQL::PendingMigrationError` naming the pending migrations (`pending`: `{version, name}` pairs, oldest first); returns `nil` when there are none. |
| `print_status(io = config.output)` | Prints `status` as a table: ✔ applied, ⏱ pending, ? missing. Prints nothing when there are no rows. |
| `print_applied_migrations`, `print_pending_migrations`, `print_rolled_back_migrations(list)` | Print a status table. |
| `update_schema_file` | Dumps the database to `schema_file_path`; `CQL::Migrator::Error` on failure. |
| `verify_schema_consistency` | `Bool`: the dump equals the file. `false` when the file is missing or the dump fails. |
| `bootstrap_schema` | `update_schema_file` with log lines. |
| `config`, `schema`, `repo` | The `MigratorConfig`, the schema, the `Repository(MigrationRecord, Int32)`. |

### `MigratorConfig`

| Property | Type | Default |
| :--- | :--- | :--- |
| `schema_file_path` | `String` | `"src/schemas/app_schema.cr"` |
| `schema_name` | `Symbol` | `:AppSchema` (constant in the generated file) |
| `schema_symbol` | `Symbol` | `:app_schema` |
| `migration_table_name` | `Symbol` | `:cql_schema_migrations` |
| `auto_sync?` | `Bool` | `true`: rewrite the schema file after `up` / `down` |
| `lock_timeout` | `Time::Span?` | `60.seconds`: how long `Migrator.new` and a run wait for another migrator's migration lock before raising `CQL::Migrator::Error`. PostgreSQL: replaces the server's `lock_timeout` for that wait only, and under 1 ms counts as 1 ms; `nil` leaves the wait to the server's `lock_timeout`. MySQL (`GET_LOCK`): whole seconds, rounded up, at least 1; `nil` waits up to a year. `CQL.configure` does not set it |
| `session_lock` | `Bool` | `true`: on MySQL, migrators take turns through `GET_LOCK`; `false` runs them unlocked (a pool of one connection, a server without `GET_LOCK`). PostgreSQL's lock is not affected |
| `output` | `IO` | `STDOUT`: where the migrator prints its tables and a migration's `say` lines. A migration built by hand (`MyMigration.new(schema)`) says to `STDOUT` unless its `output` is set |
| `verbose?` | `Bool` | `true`: `false` silences `say`, `announce` and `say_with_time` (the block still runs); the tables are still printed. `CQL.build_migrator` sets neither this nor `output`: build the config yourself to change them |
| `schema_url_env` | `String` | `"DATABASE_URL"`: the environment variable the schema file's `uri:` line reads, for the file written and for `verify_schema_consistency` |
| `schema_header` | `String?` | `nil`: text that opens the schema file in place of the `CQL::Schema.define(...) do` lines. It is written as given, not checked, so it must open the block the dumped tables close (a blank one raises `ArgumentError`); then `schema_name`, `schema_symbol` and `schema_url_env` do not shape the file. Used for the file written and by `verify_schema_consistency`; `CQL.configure` sets it as `schema_header` |

`CQL.build_migrator(schema)` builds the config from `CQL.configure` instead (the same table unless `migrations_table` is set); see the [Configuration Reference](../configuration.md#helpers).

## See Also

- [Create a Migration](../../how-to/migrations/create-migration.md)
- [Run Migrations](../../how-to/migrations/run-migrations.md)
- [Rollback Migrations](../../how-to/migrations/rollback.md)
- [Add Columns](../../how-to/migrations/add-columns.md)
- [Database Support](../database-support.md)
