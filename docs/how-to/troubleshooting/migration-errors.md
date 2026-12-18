---
description: "Find the error your migration raised, then apply its fix."
---

# Fix Migration Errors

Check which migrations have run first, as in [Check Status](../migrations/run-migrations.md#check-status). SQLite messages below come from SQLite. PostgreSQL errors go through CQL's native driver, which prints a fixed title for SQLSTATE classes whose server text can quote values; the server's own text is in `server_message`:

<!-- docs-check: setup
AppDB.table :partial_table do
  primary :id, Int64, auto_increment: true
end
schema = AppDB
migrator = AppDB.migrator
-->

```crystal
begin
  migrator.up
rescue ex : CQL::Postgres::ServerError # the PostgreSQL errors below inherit from it
  ex.message        # => "ERROR: syntax error or access rule violation (SQLSTATE 42P07)"
  ex.sqlstate       # => "42P07"
  ex.server_message # => "relation \"users\" already exists"; may quote bound values
end
```

## Table already exists

```text
SQLite3::Exception: table users already exists
CQL::Postgres::SyntaxOrAccessError: ERROR: syntax error or access rule violation (SQLSTATE 42P07)
```

**Cause:** a raw `CREATE TABLE` ran on a table that exists. `Table#create!` emits `CREATE TABLE IF NOT EXISTS`, so it never raises this. If the table is correct and only the record is missing, record the version by hand (CQL has no helper):

```crystal
# the table is migrator.config.migration_table_name: cql_schema_migrations unless you set another
AppDB.exec("INSERT INTO cql_schema_migrations (name, version) VALUES ('CreateUsers', 1)")
```

## Table not found

```text
CQL::UnknownTableError: Schema :app declares no table :comments. It declares: posts, users. ...
SQLite3::Exception: no such table: comments
CQL::Postgres::UndefinedTable: ERROR: undefined table (SQLSTATE 42P01)
```

**Cause:** the first comes from `schema.comments`, `schema.alter :comments` or a model bound to `comments` when the schema does not declare the table; declare it, or use the name the message suggests. The others mean the table was never created: run the migration that creates it first (versions run in ascending order).

## Column already exists

```text
SQLite3::Exception: duplicate column name: email
CQL::Postgres::SyntaxOrAccessError: ERROR: syntax error or access rule violation (SQLSTATE 42701)
```

**Cause:** the migration already ran, or the column was added by hand:

```crystal
migrator.applied_migrations.map(&.version) # did the migration run?
schema.tables[:users].columns.keys         # the schema's declaration, not the live database
```

## Adding a NOT NULL column fails

```text
SQLite3::Exception: Cannot add a NOT NULL column with default value NULL
CQL::Postgres::NotNullViolation: ERROR: column "name" of relation "users" contains null values (SQLSTATE 23502)
```

```crystal
# ✅ Give the column a default: it fills the rows already in the table
schema.alter :users do
  add_column :name, String, null: false, default: "Unknown"
end
```

[Add a Column With a Default](../migrations/add-columns.md#add-a-column-with-a-default) shows the migration and what to do when each row needs its own value.

## Column cannot be dropped

```text
CQL::Postgres::ServerError: ERROR: server error (SQLSTATE 2BP01)
CQL::SQLiteUnsupportedFeatureError: SQLite does not support dropping foreign keys
```

**Cause:** a foreign key or index depends on the column (2BP01). Drop them first:

```crystal
schema.alter :posts do
  remove_foreign_key :fk_posts_user_id # name CQL gives a key from references or alter; foreign_key in a
                                     # table block leaves it to the database (PostgreSQL: posts_user_id_fkey)
  remove_index :user_id              # drops idx_posts_user_id, the default name for an index on user_id
  remove_column :user_id
end
# ALTER TABLE posts DROP CONSTRAINT fk_posts_user_id; DROP INDEX IF EXISTS idx_posts_user_id; ALTER TABLE posts DROP COLUMN user_id;
```

`remove_column` emits `DROP COLUMN` whether or not the schema declares the column; the database raises if the table has no such column. SQLite cannot drop foreign keys or change column types (`SQLite does not support ALTER COLUMN syntax`), so rebuild the table:

```crystal
# SQLite, in a migration: rebuild posts without user_id (or with a new column type)
schema.exec("CREATE TABLE posts_new (id INTEGER PRIMARY KEY AUTOINCREMENT, title TEXT NOT NULL)")
schema.exec("INSERT INTO posts_new (id, title) SELECT id, title FROM posts")
schema.exec("DROP TABLE posts")
schema.exec("ALTER TABLE posts_new RENAME TO posts")
```

## Foreign key violation

```text
CQL::ConstraintError::ForeignKey: FOREIGN KEY constraint failed
CQL::Postgres::ForeignKeyViolation: ERROR: insert or update on table "posts" violates foreign key constraint "posts_user_id_fkey" (SQLSTATE 23503)
```

**Cause:** a row points at a parent that does not exist. Insert parents first, or make the column nullable and use `on_delete: :set_null`. Both are a `CQL::InvalidForeignKey`. SQLite checks foreign keys only with `foreign_keys=1`, which `CQL.build_schema` adds.

## Schema update failed

```text
CQL::Migrator::Error: Schema update failed: Unable to create directory: 'db/schema': File exists
```

**Cause:** `update_schema_file` or `bootstrap_schema` (also run by `CQL.build_migrator` and `CQL.verify_schema(auto_fix: true)`) could not write the schema file, here because a path under an existing file cannot be created; a name the dump refuses (`Cannot dump table ...`) fails the same way. After `up` and `down` with `auto_sync`, the same failure only logs a warning and keeps the old file.

```crystal
AppDB.migrator(CQL::MigratorConfig.new(schema_file_path: "src/schemas/app_schema.cr")) # a writable path
AppDB.migrator(CQL::MigratorConfig.new(auto_sync: false))                            # or no schema file
```

Rename a refused table or column first; [Dump and Validate Your Schema](../migrations/schema-dump-and-validation.md#generate-a-schema-file-from-a-database) lists the names the dump refuses.

## No migration with that version

```text
CQL::Migrator::Error: No migration with version 42
```

**Cause:** `up_to` or `down_to` got a version no registered migration has, so nothing ran. List the versions:

```crystal
CQL::Migrator.migrations.map(&.version).sort
```

## A migration raised mid-run

{% tabs %}
{% tab title="SQLite and PostgreSQL" %}
One `migrator.up` or `migrator.down` runs in a single transaction: a failure rolls back the whole run, recorded versions included, so fix the migration and run `up` again.
{% endtab %}

{% tab title="MySQL and CockroachDB" %}
Each statement commits, so earlier migrations of the run stay applied. Recover by hand:

```crystal
schema.tables.keys                                        # tables the schema declares (not the live database)
schema.exec("DELETE FROM cql_schema_migrations WHERE version = 5") # table: migrator.config.migration_table_name
schema.partial_table.drop!                                # DROP TABLE IF EXISTS partial_table
migrator.up
```
{% endtab %}
{% endtabs %}

To start a development database over, see [Refresh a Development Database](../migrations/rollback.md#refresh-a-development-database).

## See Also

- [Create a Migration](../migrations/create-migration.md)
- [Run Migrations](../migrations/run-migrations.md)
- [Add Columns](../migrations/add-columns.md)
- [Rollback Migrations](../migrations/rollback.md)
- [Configure CQL](../configuration/configure-cql.md#build_migrator-versus-schemamigrator)
- [Fix Connection Errors](connection-errors.md)
