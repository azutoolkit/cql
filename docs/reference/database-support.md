---
description: "What each adapter supports and the SQL it generates, from the dialects in src/dialects/."
---

# Database Support

In the tables, "raises" means CQL raises `CQL::DialectError` (or the subclass named) when it generates the SQL.

## Adapters and dialects

| Adapter | Dialect | URL schemes | Driver |
| :--- | :--- | :--- | :--- |
| `CQL::Adapter::SQLite` | `Expression::SqliteDialect` | `sqlite3://path`, `sqlite3::memory:` | `sqlite3` shard |
| `CQL::Adapter::Postgres` | `Expression::PostgresDialect` | `postgres://`, `postgresql://` | native `CQL::Postgres` driver (or `pg` if it registers first) |
| `CQL::Adapter::MySql` | `Expression::MySqlDialect` | `mysql://` | `mysql` shard; `require "cql/mysql"` for modern authentication/TLS |
| `CQL::Adapter::CockroachDB` | `Expression::CockroachDialect` < `PostgresDialect` | `cockroachdb://` | native driver, as `postgres://` |

| Method | Returns |
| :--- | :--- |
| `adapter.dialect` | The shared dialect instance |
| `adapter.postgres_compatible?` | `true` for PostgreSQL and CockroachDB |
| `adapter.sql_type(Int64)` | The column type (see [Column types](api/migration-dsl.md#column-types)) |
| `adapter.driver_uri(uri)` | `cockroachdb://` rewritten to `postgres://`; others unchanged |
| `query.to_sql(for: CQL::Adapter::Postgres)` | `{sql, params}` for another adapter, without a connection |

```crystal
AppDB.query.from(:users).where(name: "Ada").to_sql(for: CQL::Adapter::Postgres)
# => {"SELECT users.id, users.name, users.email FROM users WHERE users.name = $1", ["Ada"]}
```

The main model suite uses SQLite, while native-driver specs use real PostgreSQL and CockroachDB servers when
configured. The release validation matrix adds live model and transaction contracts across all four dialects;
generated-SQL tests cover the broader dialect syntax. See [Tested versions](#tested-versions) and the limits below.

## Tested versions

What CI runs against a live server. Anything else is covered by generated-SQL specs only.

| Database | Versions | Where |
| :--- | :--- | :--- |
| SQLite | the version in the `crystallang/crystal` image | every push: the whole model suite |
| PostgreSQL | 17 on every push; 14, 17 and 18 before a release | native driver, TLS probes, pool recovery and the dialect contract |
| MySQL | 8.0 (`mysql_native_password`) and 8.4 (`caching_sha2_password`, TLS required) before a release | the dialect contract; 8.4 through [`require "cql/mysql"`](../how-to/configuration/mysql.md) |
| CockroachDB | 24.3 before a release | the dialect contract |
| PgBouncer | four configurations before a release | [Poolers](../how-to/postgres-native/tls-and-poolers.md#poolers) |
| crystal-db | 0.13.1, 0.14.0, 0.15.0 and the latest release | compiled against each on every push and nightly |

PostgreSQL 11 to 18 and other poolers were run by hand with `script/pg-matrix`: see [TLS, poolers and timeouts](../how-to/postgres-native/tls-and-poolers.md).

## Dialect properties

| Property | SQLite | PostgreSQL | MySQL | CockroachDB |
| :--- | :--- | :--- | :--- | :--- |
| `display_name` | `SQLite` | `PostgreSQL` | `MySQL` | `CockroachDB` |
| Placeholders | `?` | `$1`, `$2`, ... | `?` | `$1`, `$2`, ... |
| `max_bind_params` | 999 | 32767 | 32767 | 32767 |
| `supports_returning?` (`create!` reads the row from its INSERT) | `false` | `true` | `false` | `true` |
| `supports_transactional_ddl?` (`ddl_transaction`, used by `alter`, `build`, `create!`/`drop!`/`truncate!` and the migrator, rolls DDL back) | `true` | `true` | `false` | `false` |
| `current_timestamp` | `datetime('now')` | `CURRENT_TIMESTAMP` | `NOW(3)` | `CURRENT_TIMESTAMP` |
| `structure_dump(uri)` (`db.structure_dump` adds the migration ledger's rows) | `""`; `db.structure_dump` reads `sqlite_master` | the DDL `pg_dump` prints; `CQL::Error` when it fails. Password in `PGPASSWORD`, `sslmode` in `PGSSLMODE`; other query parameters ignored | the DDL `mysqldump` prints; `CQL::Error` when it fails. Password in a 0600 option file, never an argument; `--protocol=tcp` when the URI has a port | raises |
| `db.structure_load(path)` | each statement of the file, in one transaction | `psql --single-transaction` with `ON_ERROR_STOP`; same password and TLS handling as the dump | the `mysql` client reads the file; same option file as the dump; a failed load keeps what ran | raises |
| Identifier quoting (`quote_identifiers: true`) | `"name"` | `"name"` | `` `name` `` | `"name"` |

## Queries

The release validation matrix exercises optimistic locking, nested savepoints and isolation on SQLite, PostgreSQL,
MySQL 8.0 with legacy `mysql_native_password`, MySQL 8.4 with default `caching_sha2_password` and verified TLS,
and CockroachDB 24.3. SQLite rejects explicit
`read_committed`; CockroachDB may strengthen a requested level to `serializable`. Server durability settings and
storage determine crash guarantees; CQL does not override them to claim ACID behavior.

The optional `require "cql/mysql"` integration adds modern authentication to the tested `crystal-mysql` 0.16 /
`crystal-db` 0.13 combination. It verifies TLS identity by default and rejects plaintext full-password authentication.
The original `require "mysql"` entry point alone does not gain this behavior. See
[MySQL authentication and TLS](../how-to/configuration/mysql.md)
for supported options and limitations. Do not weaken a deployment's authentication to match a legacy fixture.

| Feature | SQLite | PostgreSQL | MySQL | CockroachDB |
| :--- | :--- | :--- | :--- | :--- |
| `on_conflict(:email).do_update(:name)` | `ON CONFLICT (email) DO UPDATE SET name = EXCLUDED.name` (3.24+) | same | `ON DUPLICATE KEY UPDATE name = VALUES(name)`; any unique key fires it | same as PostgreSQL |
| `on_conflict(:email).do_nothing` | `ON CONFLICT (email) DO NOTHING` | same | `ON DUPLICATE KEY UPDATE email = email` | same as PostgreSQL |
| `back(:id)` on insert, update, delete | raises `SQLiteUnsupportedFeatureError` | `RETURNING users.id` | clause omitted | `RETURNING users.id` |
| `Insert#get(as:)`, `get!(as:)` | raises | yes | raises | yes |
| `distinct_on(:email)` | raises | `DISTINCT ON (users.email)` | raises | `DISTINCT ON (users.email)` |
| `lock(:update)`, `lock(:share, skip_locked: true)`, `lock(:update, nowait: true)` | raises | `FOR UPDATE`, `FOR SHARE SKIP LOCKED`, `FOR UPDATE NOWAIT` | same | same |
| `ilike` / `not_ilike` | `LOWER(col) LIKE LOWER(?)` | `ILIKE` / `NOT ILIKE` | `LOWER(col) LIKE LOWER(?)` | `ILIKE` / `NOT ILIKE` |
| `contains` / `starts_with` / `ends_with` | `col LIKE ? ESCAPE '!'`, the bound text's `%`, `_` and `!` escaped with `!`; ignores ASCII case | `col LIKE $1 ESCAPE '!'`; case-sensitive | `col LIKE ? ESCAPE '!'`; case follows the collation (the default ignores it) | as PostgreSQL |
| `json_eq(["a", "b"], v)` | `CAST(json_extract(col, ?) AS TEXT) = ?`, path `$.a.b`; booleans as `1` / `0` | `col #>> $1::text[] = $2`, path `{a,b}` | `JSON_UNQUOTE(JSON_EXTRACT(col, ?)) = ?`, path `$.a.b` | as PostgreSQL |
| `json_contains(value)` | raises | `col @> $1::jsonb` | `JSON_CONTAINS(col, ?)` | as PostgreSQL |
| `within_distance(lng, lat, meters)` | raises | `ST_DWithin(col::geography, ...)` | `ST_Distance_Sphere(col, ...) <= ?` (8.0.13+, SRID 4326, unverified live) | as PostgreSQL |
| `with`, `with_recursive` (CTEs) | 3.8.3+ | yes | 8.0+ | yes |
| `window(...)` | 3.25+ | yes | 8.0+ | yes |
| `union`, `union_all` | yes | yes | yes | yes |
| `intersect`, `except` | yes | yes | 8.0.31+ | yes |
| Set-operation operand with its own `limit` / `order` | `SELECT * FROM (...)` | `(...)` | `(...)` | `(...)` |
| `inner`, `left`, `right`, `cross` joins | yes | yes | yes | yes |
| `full(...)` join | emitted; needs SQLite 3.39+ | yes | raises | yes |
| `offset(n)` without `limit` | `LIMIT -1 OFFSET ?` | `OFFSET $1` | `LIMIT 18446744073709551615 OFFSET ?` | `OFFSET $1` |
| `explain` | `EXPLAIN QUERY PLAN` | `EXPLAIN` | `EXPLAIN` | `EXPLAIN` |
| `explain(analyze: true)` | raises | `EXPLAIN ANALYZE` | `EXPLAIN ANALYZE` (8.0.18+) | `EXPLAIN ANALYZE` |

Window functions and recursive CTEs are on `CQL::Query` (`AppDB.query`); model relations have `with`, `from`, `lock` and `explain`. On MySQL, quote aliases such as `rank` or `row_number` (`quote_identifiers: true`). `lock` raises `ArgumentError` for both `skip_locked:` and `nowait:`.

## Schema changes

| Feature | SQLite | PostgreSQL | MySQL | CockroachDB |
| :--- | :--- | :--- | :--- | :--- |
| `create!` | `CREATE TABLE IF NOT EXISTS` | same | same | same |
| Declared indexes | `CREATE INDEX IF NOT EXISTS` | same | `CREATE INDEX` | same as PostgreSQL |
| Partial index (`where:`) | `CREATE INDEX ... WHERE` | same | raises `MySqlUnsupportedFeatureError` | same as PostgreSQL |
| Index on an expression | `(lower(email))` as written | same | functional key part `(lower(email))`, MySQL 8.0.13+ | same as PostgreSQL |
| `concurrently: true` | ignored | `CREATE INDEX CONCURRENTLY`, `DROP INDEX CONCURRENTLY`; no transaction | ignored | ignored (every index build is online) |
| `drop!` | `DROP TABLE IF EXISTS` | same | same | same |
| `CQL::Database.create` | creates the file and its directories | `CREATE DATABASE`, over a connection to `postgres` | `CREATE DATABASE`, over a connection to no database | as PostgreSQL, over `defaultdb` |
| `CQL::Database.drop` | deletes the file and its `-wal`, `-shm`, `-journal` | `DROP DATABASE IF EXISTS`; `force: true` adds `WITH (FORCE)` (13+) | `DROP DATABASE IF EXISTS` | `DROP DATABASE IF EXISTS ... CASCADE` |
| `truncate!` | `DELETE FROM` | `TRUNCATE TABLE` | `TRUNCATE TABLE` | `TRUNCATE TABLE` |
| Auto-increment key | `INTEGER PRIMARY KEY AUTOINCREMENT` | `GENERATED ALWAYS AS IDENTITY` | `AUTO_INCREMENT` | `GENERATED ALWAYS AS IDENTITY` |
| `Bool` default | `1` / `0` | `TRUE` / `FALSE` | `TRUE` / `FALSE` | `TRUE` / `FALSE` |
| `check` | yes | yes | raises `MySqlUnsupportedFeatureError` | yes |
| Unnamed `foreign_key` in a table | unnamed | unnamed | `fk_<t>_<columns>` | unnamed |
| `collation:` on a column | `COLLATE NOCASE` (bare name) | `COLLATE "C"` (quoted) | `COLLATE utf8mb4_bin` (bare name) | as PostgreSQL |
| `comment:` on a column | not stored | `COMMENT ON COLUMN`, a statement after the table or the `ADD COLUMN` | `COMMENT '...'` in the column definition | as PostgreSQL |
| `change_comment` | nothing runs; the declaration changes | `COMMENT ON COLUMN` | `MODIFY COLUMN`, restating the column | as PostgreSQL |
| Table comment (`comment:`, `table_comment`) | not stored | `COMMENT ON TABLE`, a statement after the table | `COMMENT='...'` in `CREATE TABLE` | as PostgreSQL |
| `change_table_comment` | nothing runs; the declaration changes | `COMMENT ON TABLE` | `ALTER TABLE <t> COMMENT = '...'` | as PostgreSQL |
| `precision:` on a timestamp | type stays `TIMESTAMP` | `TIMESTAMP(p)` | `DATETIME(p)`, default `NOW(p)` | as PostgreSQL |
| `decimal` column | `NUMERIC(p, s)`: stored as a 64-bit integer or float; saving a record refuses a value neither holds exactly (more than 15 significant digits, unless they are a float's own shortest form) | `NUMERIC(p, s)`, exact | `DECIMAL(p, s)`, stored exactly but read by the `mysql` shard as `Float64`: saving a record refuses a value a float does not hand back as written | as PostgreSQL |
| `timestamptz` column (`zone: true`) | the one `TIMESTAMP` | `TIMESTAMPTZ` | the one `DATETIME` | as PostgreSQL |
| `time` column | `TIME`, kept and read as text | `TIME(p)`, read as `Time::Span` by CQL's driver | `TIME(p)`, read as `Time::Span`; read back by introspection as an interval | as PostgreSQL |
| `enum_column` | `TEXT` and a check constraint | `VARCHAR` and a check constraint | `ENUM(...)`, no check | as PostgreSQL |
| `enum_column ..., type:` | raises `SQLiteUnsupportedFeatureError` | a column of the enum type | raises `MySqlUnsupportedFeatureError` | as PostgreSQL |
| `generated:` | `GENERATED ALWAYS AS (...) STORED` | same | same | `AS (...) STORED` |
| `generated:` with `stored: false` | `... VIRTUAL` | raises `CQL::DialectError`: stored only | `... VIRTUAL` | `AS (...) VIRTUAL` |
| `add_column ..., generated:` | virtual only: a stored one raises `SQLiteUnsupportedFeatureError`, also when a rollback adds back a removed stored column | yes | yes | yes |
| `array: true` | raises `SQLiteUnsupportedFeatureError` | `<type>[]`: declared, read back and dumped; values are not bound or read by the query builder | raises `MySqlUnsupportedFeatureError` | as PostgreSQL |
| `create_view`, `drop_view` | `CREATE VIEW` / `DROP VIEW` | same | same | same |
| `create_view ..., or_replace: true` | raises `SQLiteUnsupportedFeatureError` | `CREATE OR REPLACE VIEW` | same | same |
| `create_materialized_view`, `refresh_materialized_view`, `drop_materialized_view` | raise `SQLiteUnsupportedFeatureError` | `CREATE` / `REFRESH [CONCURRENTLY]` / `DROP MATERIALIZED VIEW` | raise `MySqlUnsupportedFeatureError` | same as PostgreSQL |
| `create_enum`, `drop_enum`, `add_enum_value`, `rename_enum_value` | raise `SQLiteUnsupportedFeatureError` | `CREATE TYPE ... AS ENUM` / `DROP TYPE` / `ALTER TYPE ... ADD VALUE` / `RENAME VALUE` | raise `MySqlUnsupportedFeatureError` | same as PostgreSQL |
| `enable_extension`, `disable_extension` | raise `SQLiteUnsupportedFeatureError` | `CREATE EXTENSION IF NOT EXISTS` / `DROP EXTENSION IF EXISTS` | raise `MySqlUnsupportedFeatureError` | raise `CQL::DialectError` |
| `create_schema`, `drop_schema` | raise `SQLiteUnsupportedFeatureError` | `CREATE SCHEMA` / `DROP SCHEMA` | raise `MySqlUnsupportedFeatureError` | same as PostgreSQL |
| `add_column` | `ADD COLUMN`, with `DEFAULT`; `index: true` adds `CREATE INDEX` | same | same | same |
| `remove_column` | `DROP COLUMN` (3.35+) | yes | yes | yes |
| `rename_column` | `RENAME COLUMN` | `RENAME COLUMN` | `CHANGE old new <type> [DEFAULT ...] [NOT NULL] [AUTO_INCREMENT]` | `RENAME COLUMN` |
| `change_column` | raises `SQLiteUnsupportedFeatureError` | `ALTER COLUMN ... TYPE` | `MODIFY COLUMN <name> <type> [DEFAULT ...] [NOT NULL] [AUTO_INCREMENT]` | `ALTER COLUMN ... TYPE` |
| `foreign_key` in `schema.alter` | raises `SQLiteUnsupportedFeatureError` | `ADD CONSTRAINT` | `ADD CONSTRAINT` | `ADD CONSTRAINT` |
| `remove_foreign_key` | raises `SQLiteUnsupportedFeatureError` | `DROP CONSTRAINT` | `DROP FOREIGN KEY` | `DROP CONSTRAINT` |
| `remove_index` | `DROP INDEX IF EXISTS` | `DROP INDEX IF EXISTS` | `DROP INDEX ... ON <t>` | `DROP INDEX IF EXISTS` |
| `deferrable:` on a foreign key | `DEFERRABLE INITIALLY ...` in a table block | `DEFERRABLE INITIALLY DEFERRED` / `IMMEDIATE` | raises `MySqlUnsupportedFeatureError` | raises `DialectError` |
| `validate: false`, `validate_foreign_key`, `validate_check` | raises `SQLiteUnsupportedFeatureError` | `NOT VALID`, `VALIDATE CONSTRAINT` | raises `MySqlUnsupportedFeatureError` | same as PostgreSQL |
| `add_exclusion`, `remove_exclusion` | raise `SQLiteUnsupportedFeatureError` | `ADD CONSTRAINT ... EXCLUDE` / `DROP CONSTRAINT` | raise `MySqlUnsupportedFeatureError` | raise `DialectError` |
| `add_check`, `remove_check` | raises `SQLiteUnsupportedFeatureError` | `ADD CONSTRAINT ... CHECK` / `DROP CONSTRAINT` | raises `MySqlUnsupportedFeatureError` | same as PostgreSQL |
| `add_unique`, `remove_unique` | raises `SQLiteUnsupportedFeatureError` | `ADD CONSTRAINT ... UNIQUE` / `DROP CONSTRAINT` | `ADD CONSTRAINT ... UNIQUE` / `DROP INDEX` | same as PostgreSQL |
| `change_default` | raises `SQLiteUnsupportedFeatureError` | `ALTER COLUMN ... SET DEFAULT` / `DROP DEFAULT` | same | same |
| `change_null` | raises `SQLiteUnsupportedFeatureError` | `ALTER COLUMN ... SET NOT NULL` / `DROP NOT NULL` | `MODIFY COLUMN <name> <type> [DEFAULT ...] [NOT NULL]` | same as PostgreSQL |
| `rename_index` | raises `SQLiteUnsupportedFeatureError` | `ALTER INDEX ... RENAME TO` | `ALTER TABLE ... RENAME INDEX ... TO` | same as PostgreSQL |
| `rename_table` | `ALTER TABLE ... RENAME TO` | same | `RENAME TABLE ... TO` | same as PostgreSQL |
| Schema change inside an open transaction | SAVEPOINT | SAVEPOINT | raises | raises |
| Failed migration run | rolled back | rolled back | earlier statements stay | earlier statements stay |
| Lock between concurrent migrators | none (one writer) | `pg_advisory_xact_lock`, held by the run's transaction | `GET_LOCK` / `RELEASE_LOCK` on one connection for the run | none |

See the [Migration DSL](api/migration-dsl.md) for the full statements.

## See Also

- [Configure Database Connection](../how-to/configuration/database-connection.md)
- [Use CockroachDB](../how-to/configuration/cockroachdb.md)
- [Native PostgreSQL driver guides](../how-to/postgres-native/README.md)
- [Migration DSL](api/migration-dsl.md)
- [Error Codes](error-codes.md)
