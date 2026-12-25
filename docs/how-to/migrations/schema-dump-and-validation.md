---
description: "Generate a schema file from a live database, keep it in sync with migrations, and check that models still match it."
---

# Dump and Validate Your Schema

Schema files are written to a temporary file in the destination directory, flushed to disk, then renamed over the
destination. A failed write, flush or rename leaves the previous file intact and removes the temporary file.
Existing regular-file permissions are preserved; a new schema file is private to its creator (0600). This protects
against partial replacement, without claiming crash durability for the filesystem directory entry.

| Tool | Compares or reads | Gives |
| :--- | :--- | :--- |
| `CQL::SchemaDump` | a live database | a `CQL::Schema.define` file |
| `Migrator#verify_schema_consistency` | the database and the schema file | `Bool` |
| `CQL::ActiveRecord::SchemaValidator` | a `CQL::Schema` and the model getters | `SchemaMappingError` on a mismatch |

## Generate a Schema File From a Database

```crystal
dumper = CQL::SchemaDump.new(CQL::Adapter::SQLite, "sqlite3://db/myapp.db")
dumper.dump_to_file("src/schemas/myapp_schema.cr", :MyApp, :myapp) # creates directories, overwrites the file
dumper.close

dumper = AppDB.schema_dumper                                 # same as CQL::SchemaDump.from_schema(AppDB)
text = dumper.generate_schema_content(:AppSchema, :app_schema) # the file's text, nothing written
dumper.dump_to_file                                          # ./src/schemas/schema.cr, :AppSchema, :app_schema
dumper.close

# Opens its own connections from AppDB's URI and closes them after the block
text = CQL::SchemaDump.open(AppDB, &.generate_schema_content(:AppSchema, :app_schema))
```

{% code title="src/schemas/myapp_schema.cr" %}
```crystal
MyApp = CQL::Schema.define(
  :myapp,
  adapter: CQL::Adapter::SQLite,
  uri: ENV.fetch("DATABASE_URL", "sqlite3://db/myapp.db")) do
  table :users do
    primary :id, Int64
    text :name
    text :email
    text :role, default: "'member'"
    text :bio, null: true
    timestamps
  end

  table :posts do
    primary :id, Int64
    text :title
    integer :views, default: "0"
    bigint :user_id
    timestamps
    foreign_key [:user_id], references: :users, references_columns: [:id], on_delete: :cascade
  end
end
```
{% endcode %}

- SQLite, MySQL, PostgreSQL and CockroachDB (through the PostgreSQL path) are read. Unknown types become `text`.
- A one-column primary key gets `primary`. A composite primary key is written as ordinary columns followed by
  `primary_key [...]` in key order; its columns are written as required, also where SQLite let them be null. On SQLite a lone
  `INTEGER PRIMARY KEY` is the rowid, 64 bits wide, and is written as `Int64`, also when it was declared `Int32`.
- A text column's `collation:`, a timestamp's `precision:` (when it is not the default CQL declares) and a column's
  `comment:` are written, and a table's comment as `table_comment "..."` at the top of its block. SQLite keeps no
  comment and no precision, and a collation on a SQLite column that is not text leaves a `#` comment instead.
- On MySQL, where a plain `text` is `VARCHAR(255)`, a `TEXT` column is written with `sql_type: :text` and a `VARCHAR` of
  another length with its `size:`. `TINYTEXT`, `MEDIUMTEXT` and `LONGTEXT` are written as `TEXT`, with a `#` comment
  naming the type. The length of a string primary key and the default of a `TEXT` column are not kept, and leave a
  `#` comment.
- A PostgreSQL foreign key that is deferrable is written with `deferrable: :deferred` or `:immediate` (SQLite's is not
  read). A foreign key or check added with `validate: false` and not validated since is written like any other and
  leaves a `#` comment saying so.
- A `NUMERIC` or `DECIMAL` column becomes `decimal`, with its `precision:` and `scale:` when it declares them. MySQL's
  `UNSIGNED` and `ZEROFILL` on one are not written: the table DSL has no word for them.
- `created_at` plus `updated_at` become `timestamps`. Defaults are copied as the database reports them, as strings.
- Foreign keys are written without their `no_action` rules; a composite key is one `foreign_key` line. On SQLite a
  key declared without a column list points at the parent's primary key.
- A table, column or foreign-key name that is not a plain identifier (letters of any script, digits and underscores,
  not starting with a digit: no spaces or punctuation) raises `CQL::SchemaDump::Error` before anything is written:
  CQL's DDL does not quote names, so a schema built from it would run SQL in the name. Rename it first. A name
  that is not valid UTF-8 or not in NFC, or holds an invisible Hangul filler (U+115F, U+1160, U+3164, U+FFA0), is
  refused the same way, and a foreign key's columns, referenced table and referenced columns must be ASCII, as its
  DDL requires. The names `constraint` and `like` (any case), which unquoted DDL reads as SQL and builds a
  different table from, and a name the database folds in unquoted DDL (an A-Z letter on PostgreSQL in a UTF-8
  database; any uppercase letter, `ı` or `İ` on CockroachDB), are refused too. Other reserved words (`order`,
  `select`, `user` on PostgreSQL) pass the check and fail when the schema is built, for the same reason: rename those
  too.
- A one-column `UNIQUE` constraint becomes `unique: true` on its column, one over several columns a
  `unique [...]` line, a `CHECK` a `check "..."` line, and every other index an
  `index [...]` line (`unique: true` for a unique index, `where: "..."` for a partial one, an expression as a
  string: `index [:tenant_id, "lower(email)"], name: "..."`). A name is kept (`name: "..."`) when CQL's DDL can write
  it: a plain ASCII identifier of at most 63 characters; an index named `idx_<table>_<columns>` needs none, as
  that is the name the DSL gives it. PostgreSQL reports a check as it stores it (`(price > 0)`). MySQL has one
  object for a unique index and a `UNIQUE` constraint: on one column it is written `unique: true`, on several
  `unique`. The migrations table is dumped like any other.
- A primary key the database does not number is written with `auto_increment: false`: a string key, an integer key
  without `AUTO_INCREMENT` on MySQL, and on SQLite any key not declared exactly `INTEGER`.
- What the table DSL cannot write is not dropped in silence; each leaves a `#` comment in the table's block and a
  warning in the log: a descending, NULLS FIRST, prefix, `INCLUDE` or non-B-tree index
  (and any PostgreSQL exclusion constraint), one with an operator class or collation of its own, an index on a SQLite
  generated column, an expression index on MySQL or one whose name the DDL could not keep, a name the DDL could not keep, and every `CHECK` on MySQL, where CQL's DDL writes none.
  A SQLite index with a collation is written, with a comment that the collation is not. Not reported:
  `NULLS NOT DISTINCT` and a deferrable constraint on PostgreSQL.

{% hint style="info" %}
The `uri:` line reads `DATABASE_URL` and falls back to the dumped URI without its password, so the app must set
`DATABASE_URL` to connect with credentials. The fallback keeps the user name and only the known non-secret query
parameters (`CQL::SchemaDump::FALLBACK_URI_PARAMS`: `sslmode`, pool sizes, timeouts, SQLite pragmas); it drops the
others and the fragment. To read another variable, pass `env_var: "ANALYTICS_DATABASE_URL"` to `dump_to_file`, or
set `schema_url_env:` on a `MigratorConfig` you build (`CQL.configure` has no setting for it).
{% endhint %}

## Keep the File in Sync With Migrations

```crystal
config = CQL::MigratorConfig.new(
  schema_file_path: "src/schemas/app_schema.cr",
  schema_name: :AppSchema,
  schema_symbol: :app_schema,
  auto_sync: true
)
migrator = AppDB.migrator(config)  # writes nothing yet
migrator.up                        # writes the file after every up and down; a failed write warns, keeps the old file
migrator.update_schema_file        # on demand, raises CQL::Migrator::Error; bootstrap_schema does the same
```

A schema declared some other way than `CQL::Schema.define` (a framework's own helper) can still be the generated
file: `schema_header:` replaces the opening lines, and the dumped tables and the closing `end` follow it. The header is
the whole declaration, so `schema_name`, `schema_symbol` and `schema_url_env` no longer shape the file. Set it on
`CQL.configure` (`c.schema_header = ...`) as well when `CQL.build_migrator` or `CQL.verify_schema` writes or checks the file.

```crystal
config = CQL::MigratorConfig.new(
  schema_file_path: "src/db/schema.cr",
  schema_header: "# Generated from the database by the migrator. Do not edit.\nAppDB = Azu::CQL.schema :app_db do",
)
```

## Check the File for Drift

```crystal
abort "src/schemas/app_schema.cr is out of date" unless migrator.verify_schema_consistency

CQL.verify_schema(AppDB)                 # => false for a stale file, which is left as it is
CQL.verify_schema(AppDB, auto_fix: true) # rewrites a stale file (with auto_sync on) and returns true
```

`verify_schema_consistency` regenerates the text and compares it exactly, so hand edits count as drift. It returns
`false` when the file is missing, differs, or the database cannot be read. `CQL.verify_schema` builds its migrator
from `CQL.configure`.

## Dump Raw DDL

```crystal
ddl = CQL::Adapter::Postgres.dialect.structure_dump(URI.parse("postgres://app:secret@db.internal:5432/app_db"))
File.write("db/structure.sql", ddl)
```

| Adapter | Runs |
| :--- | :--- |
| PostgreSQL | `pg_dump --no-comments --schema-only` with the URI's user, database, host and port; the password goes in `PGPASSWORD` and the `sslmode` query parameter in `PGSSLMODE`. Other query parameters are ignored |
| MySQL | `mysqldump --no-data --skip-comments --compact` with the URI's user, host, port and database, plus `--protocol=tcp` when the URI has a port. The password goes in a temporary option file that only its owner can read (`--defaults-extra-file`), deleted when `mysqldump` exits. A database name starting with `-` raises `CQL::Error` |
| SQLite | nothing: returns `""` |
| CockroachDB | nothing: raises `CQL::DialectError` (use `SHOW CREATE ALL TABLES`) |

`structure_dump` waits for the tool and returns what it printed. It raises `CQL::Error` with the tool's error output
when the tool fails, and when it is not installed.

## Validate Models Against the Schema

```bash
CQL_VALIDATE_SCHEMA_MAPPINGS=1 crystal spec   # checks every model before the first example
```

```text
CQL schema mapping error in User: schema column `users.name` type String does not match model getter `name` type Int32. Update the schema column or the model property type.
```

```crystal
# At boot, before the server starts: the same check, one model at a time
CQL::ActiveRecord::SchemaValidator.validate_model!(
  "User", AppDB, :users,
  {"id" => "Int64 | ::Nil", "name" => "String"}, # getter name => type name
  primary_key: :id
)
```

With the variable set, each model runs the check once, after the program's top-level code. That suits specs, which
start after it, but an app that blocks in `server.listen` never reaches it, so call `validate_model!` there.

- A model whose table is not in the schema fails, and so does a table whose primary key is not the model's
  `primary_key:`.
- Only columns with a zero-argument getter of the same name are compared. `Nil` is ignored, so `Int64?` matches an
  `Int64` column, and a `UUID` getter matches a `String` column. See [Fix Schema Mapping Errors](../troubleshooting/schema-mapping-errors.md).

## Ask the Database What It Holds

`schema.database` reads the live catalog, so a data migration or a boot check can look before it acts:

{% code title="check.cr" %}
```crystal
db = AppDB.database
AppDB.exec("UPDATE posts SET slug = lower(title)") if db.column?(:posts, :slug)
raise "run the migrations first" unless db.table?(:posts)
```
{% endcode %}

Every call reads the database again. See the [Database Introspection Reference](../../reference/api/database-introspection.md).

## See Also

- [Run Migrations](run-migrations.md)
- [Create a Migration](create-migration.md)
- [Fix Schema Mapping Errors](../troubleshooting/schema-mapping-errors.md)
- [Configure CQL](../configuration/configure-cql.md)
