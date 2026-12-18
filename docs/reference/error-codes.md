---
description: "Every error class CQL defines, what raises it, and its message."
---

# Error Codes

CQL's own classes inherit from `CQL::Error < Exception`.

<!-- docs-check: setup
user = User.new("", "")
-->

```crystal
begin
  user.save!
rescue ex : CQL::RecordInvalid  # an invalid record (a Validations::ValidationError)
  ex.message                    # => "name must be present,email must match the pattern /@/"
  ex.error_fields               # => [:name, :email]
rescue ex : CQL::RecordNotSaved # a before_* callback returned false
rescue ex : CQL::Error          # anything else CQL raises
end
```

## Core errors (`src/exceptions.cr`)

| Class | Raised by | Message and fields |
| :--- | :--- | :--- |
| **`CQL::Error`** | Raised directly for model and table misuse; see the next table | free text |
| **`CQL::RecordInvalid`** | An invalid record, always as its subclass `CQL::ActiveRecord::Validations::ValidationError` (see [Active Record errors](#active-record-errors)) | the error messages joined by `,`; `validation_errors`, `error_messages`, `error_fields` |
| **`CQL::RecordNotSaved`** | `save!` when a callback halted the save | `"Failed to save the record"` |
| **`CQL::DestroyedRecord`** | `save`, `save!`, `update!`, `touch`, `update_columns`, `increment!`, `toggle!` or `Model.create!(record)` on a record deleted with `delete!` (its id is cleared, so a save would insert the row again); a soft-deleted record is not refused | `"Post was deleted: cannot save it (a save would insert the row again)"` |
| **`CQL::ReadOnlyRecord`** | `save`, `update!`, `touch`, `delete!`, `force_delete!`, `restore!`, `Model.update!(record)`, `Model.create!(record)` or a collection's `delete(record)` on a record read through `readonly` or marked with `readonly!`; `update_all` or `delete_all` on a `readonly` relation | `"Post is read-only (...): cannot save it"`, `"This Post relation is read-only: cannot delete_all"` |
| **`CQL::PromiseTimeout`** | `CQL::Promise#await(limit)` when the work has not finished in time; the work keeps running | `"The promise did not finish within 00:00:02; it keeps running, ..."`; `timeout` |
| **`CQL::ShardMigrationError`** | A migrator on a sharded schema failed on one shard; the shards before it keep what they applied, the ones after it were not migrated | `"Migration error: shard :s1 failed, and the shards after it were not migrated ..."`; `shard`, `cause` |
| **`CQL::ShardNotSelectedError`** | A statement on a `CQL::ShardedSource` that no shard key, `CQL.connected_to(shard:)` or `default:` shard places; nothing was sent | `"No shard selected for this statement: run it inside CQL.connected_to(shard: ...) ..."`; `shards` |
| **`CQL::ShardKeyMissingError`** | A statement on a sharded table (`shard_by`) whose WHERE gives no key, or keys on several shards, outside `CQL.connected_to(shard:)`; nothing was sent | `"Refused a statement on the sharded table :posts: its key is not given. ..."`; `table`, `column`, `shards` |
| **`CQL::CrossShardError`** | One statement or transaction would span shards: keys for two shards, a key that contradicts `connected_to(shard:)`, insert rows for two shards, or a statement for another shard inside a transaction; nothing was sent | `"Refused a statement for shard :s1: the transaction began on shard :s0, ..."`; `expected`, `actual` |
| **`CQL::ReadOnlyError`** | A write (INSERT, UPDATE, DELETE, DDL, or a locking read: `FOR UPDATE`, `FOR SHARE`, `LOCK IN SHARE MODE`) inside `CQL.while_preventing_writes`, or inside `CQL.connected_to` with a role other than `:writing` unless `prevent_writes: false`; raised before the statement is sent | `"Refused this insert statement: writes are prevented while connected to role :reading. ..."`; `operation`, `role` |
| **`CQL::StrictLoadingViolationError`** | Reading an association that was not preloaded (iterating a has_many or many_to_many collection, a `belongs_to`, `has_one`, `through:` or polymorphic association) on a strict record: read through `strict_loading`, of a `strict_loading_by_default` model, or marked with `strict_loading!`; not with `strict_loading_violation = :log` | `"Post is strict loading, so its :user association must be preloaded (...)"`; `model`, `association` |
| **`CQL::InvalidSignature`** | `find_signed!` with a token that was changed, signed with another secret, made for another table or purpose, or expired | `"User: the signed id is invalid, expired, or for another purpose"` |
| **`CQL::RecordNotFound`** | `save`, `save!` and `update!` of a saved record, `Model.update!(record)` and `Model.update!(id, ...)`, when the `UPDATE` matched no row and a lookup by primary key finds none; not when `DirtyTracking` sends no `UPDATE` | `"User: the UPDATE matched no row (it was deleted, or its insert rolled back)"`; never the id |
| **`CQL::RecordNotFound`** | Assigning `<name>_attributes=` (`accepts_nested_attributes_for`) a row whose `:id` is not one of the owner's records | `"Post: a nested row names an id that is not among the records of this association"`; never the id |
| **`CQL::OptimisticLockError`** | `update!` and `delete!` on a model with `optimistic_locking`, and `Update#with_optimistic_lock(...).commit`, when no row matched the version | `"Record has been modified by another process"`; `model_class`, `id`, `expected_version`, `actual_version` (`update!` and `delete!` set `model_class`, `id` and `expected_version`; `with_optimistic_lock(...).commit` sets `expected_version`). The message names the model and versions, never the id |
| **`CQL::DialectError`** | SQL generation for a feature the adapter lacks; see [Dialect errors](#dialect-errors) | `"SQLite does not support DISTINCT ON\n\nWorkaround:\n..."`; `dialect`, `feature`, `workaround` |
| **`CQL::SQLiteUnsupportedFeatureError`** < `DialectError` | SQLite: `back(...)` on insert, update or delete; `change_column`; `add_foreign_key`, `remove_foreign_key`, `add_check`, `remove_check`, `add_unique`, `remove_unique`, `change_default`, `change_null` and `rename_index` in `schema.alter`; `add_column` with a `"CURRENT_TIMESTAMP"` default on a `Time` column; `create_view ..., or_replace: true`; materialized views; enum types (`create_enum` and its verbs, `enum_column ..., type:`); `enable_extension`, `disable_extension`, `create_schema`, `drop_schema`; `add_column ..., generated:` without `stored: false` | `"SQLite does not support ALTER COLUMN syntax"` |
| **`CQL::MySqlUnsupportedFeatureError`** < `DialectError` | MySQL: a table with `check`; `add_check` and `remove_check` in `schema.alter`; materialized views; enum types (`create_enum` and its verbs, `enum_column ..., type:`); `enable_extension`, `disable_extension`, `create_schema`, `drop_schema` | `"MySQL does not support CHECK constraints (...)"` |

`CQL::Error` messages raised directly:

| Message | Raised by | Example |
| :--- | :--- | :--- |
| `No attributes to update` | `Model.update!(id, {} of Symbol => DB::Any)` | |
| `Column <name> cannot be null` | `Model.update!(id, attrs)` setting `nil` on a `NOT NULL` column | |
| `Invalid type for column <name>: expected <T>, got <U>` | `Model.update!(id, attrs)` with a wrongly typed value | |
| `Cannot touch on a new record object` | `touch` on an unsaved record | `User.new.touch` |
| `Primary key overflow: <id> exceeds Int32 range` | `create!` on a `Model(Int32)` | |
| `Record must be persisted for optimistic locking`, `Version value missing for optimistic locking` | `update!` on an `optimistic_locking` model | |
| `No version column found in table '<t>' ...` | `to_sql` and `commit` of an `Update` with `with_optimistic_lock` and no version column on the table (a `column:` the table lacks raises `CQL::UnknownColumnError`) | |
| `Table name cannot be empty` / `cannot contain spaces` / `cannot start with a number` | `schema.table`, `CQL::Table.new` | `CQL::Table.new(:"1users", AppDB)` |
| `<tool> failed: <error output>`, `<tool> could not be run: <cause>` | `db.structure_dump` / `dialect.structure_dump` and `db.structure_load` on PostgreSQL and MySQL when `pg_dump`, `mysqldump`, `psql` or `mysql` fails or is not installed | `"pg_dump failed: pg_dump: error: connection to server ... failed"` |
| `<tool> would read the database name "<name>" as an option` | `dialect.structure_dump` and `db.structure_load` on MySQL when the URI's database name starts with `-` | `mysqldump would read the database name "--all-databases" as an option` |

### Dialect errors

| Feature | Raises on | Error |
| :--- | :--- | :--- |
| `lock(...)` (row locking) | SQLite | `DialectError` |
| `explain(analyze: true)` | SQLite | `DialectError` |
| `distinct_on` | SQLite, MySQL | `DialectError` |
| `json_contains` | SQLite | `DialectError` |
| `within_distance` | SQLite | `DialectError` |
| `full(...)` join | MySQL | `DialectError` |
| `Insert#get` / `get!` | SQLite, MySQL | `DialectError` (`INSERT ... RETURNING`) |
| `dialect.structure_dump`, `db.structure_dump`, `db.structure_load` | CockroachDB | `DialectError` |
| `schema.alter`, `schema.build`, a table's `create!` / `drop!` / `truncate!`, `Migrator.new` inside an open transaction; `up`, `up_to`, `down`, `down_to`, `rollback` there only when they have a migration to run (with nothing to do they return) | MySQL, CockroachDB | `DialectError` (`"MySQL does not support schema changes inside a transaction"`), raised before any DDL runs |
| `back(...)` on insert, update, delete | SQLite | `SQLiteUnsupportedFeatureError` |
| `change_column`, `add_foreign_key`, `remove_foreign_key`, `add_check`, `remove_check`, `add_unique`, `remove_unique`, `change_default`, `change_null`, `rename_index` in `schema.alter`; `add_column` with a `"CURRENT_TIMESTAMP"` default on a `Time` column | SQLite | `SQLiteUnsupportedFeatureError` |
| `check`; `add_check`, `remove_check` in `schema.alter` | MySQL | `MySqlUnsupportedFeatureError` |

## Constraint violations

A statement the database refuses for a unique, foreign key, not-null or check constraint raises an error that carries
one of four names, on every engine. They are modules, so `rescue` works with any of them:

| Name | Violation | PostgreSQL SQLSTATE |
| :--- | :--- | :--- |
| **`CQL::RecordNotUnique`** | a unique index, unique constraint or primary key | `23505` |
| **`CQL::InvalidForeignKey`** | inserting a missing parent, or deleting a parent that has children | `23503` |
| **`CQL::NotNullViolation`** | `NULL` in a `NOT NULL` column (MySQL: also an omitted column with no default) | `23502` |
| **`CQL::CheckViolation`** | a check constraint | `23514` |

All four include **`CQL::StatementInvalid`**, which gives `message` (the database's), `constraint` and `table`
(`nil` when the database does not say them).

| Engine | Class raised | `constraint` | `table` |
| :--- | :--- | :--- | :--- |
| Native PostgreSQL driver (also CockroachDB) | its own `CQL::Postgres::UniqueViolation`, `ForeignKeyViolation`, `NotNullViolation`, `CheckViolation`, unchanged | yes | yes |
| `pg` shard (PostgreSQL, CockroachDB) | `CQL::ConstraintError::Unique`, `ForeignKey`, `NotNull`, `Check` (`< CQL::ConstraintError < CQL::Error`) | yes | yes |
| MySQL | the same `CQL::ConstraintError` subclasses | unique, foreign key and check | unique (MySQL 8.0.19+) and foreign key |
| SQLite | the same `CQL::ConstraintError` subclasses | check, and an expression index's name | unique and not null |

A `CQL::ConstraintError` also has `kind` (`Unique`, `ForeignKey`, `NotNull`, `Check`), `columns` (`["email"]` where
the database names them: SQLite unique and not null, MySQL not null, the `pg` shard's not null) and `cause`, the
driver's own exception.

```crystal
begin
  User.create!(email: "ada@example.com")
rescue ex : CQL::RecordNotUnique
  ex.constraint # => "idx_users_email" (nil on SQLite, which names the columns instead)
end
```

Not translated: a deferred foreign key that fails at `COMMIT` (the transaction raises the driver's error), SQL
sent on a raw `DB::Connection` taken from `schema.transaction` or `with_connection`, and MySQL errors in a language
other than English (the `mysql` shard drops the error number, so CQL reads the message; set `lc_messages=en_US`).
`message` is the database's own: MySQL's names the duplicate value (`Duplicate entry 'ada@example.com' ...`), so redact
it before logging. `StatementInvalid` covers these four violations only, not every failed statement.

{% hint style="info" %}
The `sqlite3` shard raises a failed statement's error a second time when it closes that statement, which happens
when the schema's pool is closed (`schema.close`). That error is the driver's own and is not translated.
{% endhint %}

## Active Record errors

| Class | Raised by | Message |
| :--- | :--- | :--- |
| **`CQL::ActiveRecord::Validations::ValidationError`** < `CQL::RecordInvalid` | `validate!`, `save!` and the instance `create!` on an invalid record; `save` returns `false` instead. Class-level `Model.create!(**attrs)` does not validate. | the error messages joined by `,`; `error_fields`, `error_messages` |
| **`CQL::ActiveRecord::SchemaMappingError`** | `Model.schema` when no `CQL::Schema.define` block, or more than one, declares the inferred table; with `CQL_VALIDATE_SCHEMA_MAPPINGS=1`, after the program's other top-level code has run, when the table is missing, a getter type differs from the column type, or the primary key column differs (for a composite key: the `primary_key:` columns are not the table's key, in order) | ``CQL schema mapping error in User: schema column `users.age` type Int32 does not match model getter `age` type Int64. ...`` |
| **`CQL::ActiveRecord::Relations::BaseRelation::RelationError`** | Instance `delete!` / `force_delete!` with a `has_many ..., dependent: :restrict_with_error` that has records, or a `dependent: :destroy` child whose `delete!` returns `false`; a `DB::Error` inside an association operation (not a native `CQL::Postgres::ConnectionLost`, which is not a `DB::Error`) | `"Cannot delete record because dependent posts exist"`, `"... could not be deleted"`, `"Database operation failed (DB::MappingException)"`, with the original error as `cause`. The cause keeps its message, which can quote row values, and logging the error with `exception:` or leaving it unhandled prints it (`Caused by:`): redact before shipping logs |
| **`...::AssociationNotFound`** < `RelationError` | `first` / `last` on an empty `has_many` collection; updating a missing `has_one` / `belongs_to` target | `"No records found in collection"`, `"No profile to update"` |
| **`...::InvalidAssociation`** < `RelationError` | Reading a `belongs_to ..., optional: false` whose key is `nil` or `0`; clearing a non-optional `belongs_to` | `"Required association user foreign key is nil or 0"` |
| **`...::UnsavedRecord`** < `RelationError` | Association operations on an unsaved owner | `"Cannot operate on unsaved record"` |
| **`CQL::ActiveRecord::Scopes::ScopeError`** < `ArgumentError` | An error raised while a scope's body runs, other than an `ArgumentError`, a `CQL::UnknownColumnError` or a `CQL::UnknownTableError` (those pass through as they are) | `"Error in scope 'recent' (DB::Error)"`, with the original error as `cause`; as with `RelationError`, the cause's message can quote row values |

## Schema and migration errors

| Class | Raised by | Message |
| :--- | :--- | :--- |
| **`CQL::UnknownTableError`** < `Schema::Error` | A table the schema does not declare: `schema.<name>`, `schema.fetch_table`, `schema.alter`, `insert.into`, `update.table`, `delete.from` / `using`, `query.from`, and any use of a model whose `db_context` names such a table. Getters: `table`, `schema`, `declared` | `"Schema :app declares no table :postz. Did you mean :posts? It declares: comments, posts, users. Declare it with `table :postz` in the schema, or run the code that declares it (a migration's create_table) before this."`; for a model: `"Post is bound to table :postz (db_context), which schema :app does not declare. ..."` |
| **`CQL::UnknownColumnError`** | A column its table does not declare: `table.<name>`, `table.fetch_column`, `values` and `set`, `where` and `select` of a query, `Model.table_column`, and an attribute given to `update!`, `update_columns` or `touch` that the model's table lacks. Getters: `column`, `table`, `declared` | `"Table :users declares no column :emial. Did you mean :email? It declares: email, id. Declare it in the table block of the schema, or add it with add_column in a migration."`; from a query, `"The query's tables (users, posts) declare no column :nope. ..."` |
| **`CQL::SubclassNotFound`** | Reading a row of a single-table inheritance hierarchy whose inheritance column holds a name that no class in the hierarchy has as its `sti_name`, or reading such a row through a subclass that is not that row's class. Getters: `model`, `column`, `value` | `"Animal cannot build a row whose type is \"Bird\": no subclass of Animal has that sti_name"`; through a subclass, `"Dog cannot build a row whose type is \"cat\": that row's class is not Dog or a subclass of it"` |
| **`CQL::Schema::InvalidURIError`** < `Schema::Error` | `Schema.define` / `Schema.new`: unparseable URI, no path, a PostgreSQL or CockroachDB URI with an empty host and no `?host=` or `PGHOST`, a MySQL URI with an empty host, an unknown scheme | `"Invalid URI format"`, `"Missing host in MySQL URI"`, `"Unsupported database type: oracle"` |
| **`CQL::Migrator::Error`** | `update_schema_file` and `bootstrap_schema` (also run by `CQL.build_migrator`, `CQL.bootstrap_schema` and `CQL.verify_schema(auto_fix: true)`) when the dump or the write fails; after `up` / `down` with `auto_sync` the same failure only logs a warning and keeps the old file; `up_to` / `down_to` with a version no migration has; `Migrator.new` when two migrations share a version, before it creates or records anything; `up` when another migrator recorded a migration's version during the run; `up` when, while it waited for the migration lock, another migrator rolled back a migration older than those it picked (nothing more runs); on PostgreSQL and MySQL, `Migrator.new` or a run with migrations to run when another migrator holds the migration lock past `MigratorConfig#lock_timeout` (nothing more runs); on MySQL also when the pool allows one connection (`max_pool_size=1`) or the server cannot take the lock | `"Schema update failed: <cause>"`, `"No migration with version 42"`, `"Migrations A and B share version 7; renumber the one cql_schema_migrations does not list. If it already ran, first insert ..."`, `"Another migrator holds the migration lock on cql_schema_migrations; gave up after 60.0 s (MigratorConfig#lock_timeout) and ran nothing. ..."`, `"Another migrator rolled back AddUsers while this one waited for the migration lock; AddPosts and newer were not applied"` |
| **`CQL::Database::TableNotFound`** | The readers of one table on `schema.database` (`table`, `columns`, `primary_key`, `indexes`, `foreign_keys`, `unique_constraints`, `checks`) for a table the live database does not have; `#table` is the name asked for | `"The database has no table \"nope\"; it has posts, users"` |
| **`CQL::Database::ViewNotFound`** | `schema.database.view(name)` for a view the live database does not have | `"The database has no view \"totals\"; it has active_users"`; `view` |
| **`CQL::SchemaDump::Error`** | `SchemaDump` for an unknown adapter or a failed connection; `generate_schema_content` and `dump_to_file` (before writing anything) for a name a schema built from the dump would not reproduce, listed below. Through a migrator it reaches you wrapped in `Migrator::Error` | `"Failed to connect to database: ..."`, `"Cannot dump table ..."` |
| `KeyError` | `schema.tables[:name]` and `table.columns[:name]`, which are plain hashes, for an unknown name; `fetch_table` and `fetch_column` raise the errors above instead, and `tables[:name]?` answers `nil` | `"Missing hash key: :name"` |

`CQL::SchemaDump::Error` refuses these names, as CQL's DDL writes names unquoted. `<kind>` is `name` (the table's), `column`, `foreign key column`, `referenced table` or `referenced column`, and the name is printed escaped (`String#dump`), so an invisible character shows.

| Message ends with | Name refused | Example |
| :--- | :--- | :--- |
| `is not a plain identifier; CQL's DDL does not quote names, so building a schema from it would run SQL in the name. Rename it first` | Anything but letters of any script, digits and `_` (or starting with a digit); not valid UTF-8; not in NFC; holding a Hangul filler (U+115F, U+1160, U+3164, U+FFA0) | `Cannot dump table "notes": column "a\u3164" is not a plain identifier; ...` |
| `is a keyword CQL's unquoted DDL reads as SQL, so the schema would build differently. Rename it first` | `constraint` and `like`, in any case | `Cannot dump table "notes": column "constraint" is a keyword ...` |
| `is folded to "<folded>" by the database in CQL's unquoted DDL, so it would name another table or column. Rename it first` | A name the dialect's `fold_unquoted_name` changes: an A-Z letter on PostgreSQL; any uppercase letter, `ı` or `İ` on CockroachDB | `Cannot dump table "Users": name "Users" is folded to "users" ...` |
| `is not an ASCII identifier, which CQL's foreign key DDL requires, so the dumped schema would not build. Rename it first` | A foreign key column, referenced table or referenced column outside `CQL::Identifier::PATTERN` | `Cannot dump table "posts": foreign key column "caf\u00E9_id" is not an ASCII identifier, ...` |
| `is not one of cascade, restrict, set_null, set_default, no_action` | An `on_delete` / `on_update` rule CQL does not model | `Cannot dump table "posts": foreign key rule "weird" is not one of ...` |

`CQL::PendingMigrationError` (a `CQL::MigrationError`) is raised by `Migrator#check_pending!` when loaded migrations are not applied: `Migration error: 2 migrations are pending: CreatePosts (20260101), AddSlug (20260102). Apply them with Migrator#up, or the migrate task.` Its `summary` is the same without the `Migration error: ` prefix, and its `pending` holds each `{version, name}`. Fix: run the migrations (`migrator.up`, or the `migrate` task).

A failing statement inside `up` or `down` raises the driver's own exception. On SQLite and PostgreSQL the whole `up` / `down` run rolls back; on MySQL and CockroachDB each statement commits on its own. To refuse a rollback, raise any exception from `down`. `CQL::IrreversibleMigration` (a `CQL::MigrationError`) is raised when a migration written with `change` is rolled back and one of its changes was not told what it undoes (also by `CQL::AlterTable#inverse_statements`), and for a migration with `up` and neither `down` nor `change`; its message names what to add (see [Inverses](api/migration-dsl.md#inverses)). A migration with neither `change` nor `up` raises `CQL::MigrationError` when applied.

`CQL::ProtectedEnvironmentError` is raised by `CQL::Database.drop` (and `schema.database.drop`), `CQL::Database.reset` and `schema.database.structure_load` in a protected
environment (`CQL.config.protected_environments`), before anything is dropped. It has `task` and `environment`;
set `CQL_ALLOW_DESTRUCTIVE=1` for the one command to run it anyway.

## Native PostgreSQL driver errors

All inherit from `CQL::Postgres::Error < CQL::Error`. Messages never contain credentials or bound values.

| Class | Raised when |
| :--- | :--- |
| `ProtocolError` | The bytes on the wire do not follow protocol 3.0 |
| `UnrecognizedStartupReply` < `ProtocolError` | The first reply is not a protocol message (e.g. CockroachDB answering HTTP/2) |
| `UnsupportedProtocol` | The server speaks no protocol version the connection may use |
| `AuthenticationError` | The authentication exchange cannot complete |
| `TLSRefused` | `sslmode` requires TLS and the server refused it or the handshake / certificate check failed |
| `ConnectionLost` | The socket failed during or after a request, so the statement may have run; crystal-db's pool does not retry it |
| `ConnectionClosed` < `ConnectionLost` | The connection was already closed, so nothing was sent; through crystal-db it is the `cause` of a `DB::ConnectionLost`, which the pool retries |
| `QueryTimeout` | No answer within the read timeout; the statement is canceled on the server |
| `PoolTimeout` / `PoolClosed` | The `AsyncEngine` pool had no free connection in time / is closed |
| `CircuitOpen` | The native engine temporarily refuses new connections after repeated connect/setup failures; wait for `connect_retry_delay` and investigate the underlying outage: [Circuit Breaking](../how-to/postgres-native/async-engine.md#circuit-breaking) |
| `TransactionClosed` | A `TransactionScope` was used after its transaction ended |
| `WrongFiber` | A `RowStream` or `TransactionScope` was used by another fiber; open a separate stream or transaction in that fiber |
| `StreamClosed` | A `RowStream` was read after its block ended or its statement failed |
| `UnsupportedValue` | A valid PostgreSQL value Crystal cannot represent (infinite or far-out dates) |
| `ServerError` | The server sent an ErrorResponse; fields `severity`, `sqlstate`, `server_message`, `detail`, `hint`, `position`, `schema`, `table`, `column`, `constraint`, `routine`; `stale_plan?` |

`ServerError.from` picks a subclass by SQLSTATE, then by SQLSTATE class.

<details>
<summary>ServerError subclasses by SQLSTATE</summary>

| Subclass | SQLSTATE | Parent |
| :--- | :--- | :--- |
| `IntegrityViolation` | class `23` | `ServerError` |
| `UniqueViolation` / `ForeignKeyViolation` / `NotNullViolation` / `CheckViolation` | `23505` / `23503` / `23502` / `23514` | `IntegrityViolation`; each also includes `CQL::RecordNotUnique` / `InvalidForeignKey` / `NotNullViolation` / `CheckViolation` ([Constraint violations](#constraint-violations)) |
| `TransactionRollback` | class `40` | `ServerError` |
| `SerializationFailure` / `DeadlockDetected` | `40001` / `40P01` | `TransactionRollback` |
| `SyntaxOrAccessError` | class `42` | `ServerError` |
| `UndefinedTable` / `UndefinedColumn` | `42P01` / `42703` | `SyntaxOrAccessError` |
| `InvalidAuthorization` | class `28` | `ServerError` |
| `QueryCanceled` | `57014` | `ServerError` |
| `LocalCancel` | a cancel the driver issued itself | `QueryCanceled` |

</details>

`message` keeps the server's wording only for value-free SQLSTATE classes (`08 0A 23 25 28 3D 53 54 55 57 58`); otherwise it is a fixed title such as `"ERROR: syntax error (SQLSTATE 42601)"`. See the [native PostgreSQL driver guide](../how-to/postgres-native/README.md).

## crystal-db and standard errors

| Class | Raised by | Message |
| :--- | :--- | :--- |
| `DB::NoResultsError` | `find!`, `find_by!`, `first!` and `last!` (class and `QueryBuilder`); `Repository#find!`; `Query#get!`; `Insert#get!`; reading a `belongs_to ..., optional: false` whose target is gone | `"No records found with id=999"`, ``"No records found with conditions: {email: "x"}"``, `"No records found"`, `"The query returned no row"`, `"The insert returned no row"` |
| `DB::ConnectionRefused` | Opening a connection fails (crystal-db's first connect; the native driver maps transport and TLS failures to it) | |
| `DB::PoolTimeout`, `DB::PoolRetryAttemptsExceeded` | A saturated pool; a failed lazy reconnect | |
| `URI::Error` | `CQL.build_schema` with a `db` URL `URI.parse` rejects, such as `sqlite3://:memory:` | `"Invalid URI: bad port at character 11"` |
| Driver errors (`SQLite3::Exception`, MySQL and `pg` errors, `CQL::Postgres::ServerError`) | A statement the database rejects, other than a [constraint violation](#constraint-violations) | |

## `ArgumentError`

There is no `ConfigurationError` or `ColumnNotFound` class. A table or column that is not declared raises `CQL::UnknownTableError` or `CQL::UnknownColumnError`, listed above (`CQL::Database::TableNotFound` is about the live database). These raise `ArgumentError`:

| Raised by | Message |
| :--- | :--- |
| `CQL.configure` validation | see [Configuration Reference](configuration.md#validation-messages) |
| A filter block that names a table the query does not read from | `"The query has no table or alias :user. Did you mean :users? It reads from: users. Add it with from or a join, or use one of these."` |
| A table, column, index, constraint or foreign key name with characters other than letters, digits and `_` | ``"Invalid foreign key name "bad name": only letters, digits and underscores are allowed, ..."`` |
| `lock(skip_locked: true, nowait: true)`; `lock(:other)` | `"Use skip_locked or nowait, not both"`, `"Unknown lock mode :other (use :update or :share)"` |
| `do_update` / `do_nothing` without `on_conflict`, or `on_conflict` without columns | `"Call on_conflict(...) before do_update"` |
| `Insert#get` without `back` | ``"Insert#get needs the columns to return; call `back` first"`` |
| `foreign_key` with mismatched column counts | `"Number of columns (...) must match number of referenced columns (...)"` |
| An index name longer than 63 characters | ``"Index name "..." is longer than 63 characters; give the index a shorter name"`` |
| `find_each` / `find_in_batches` / `insert_all` with `batch_size <= 0` | `"batch_size must be positive, got 0"` |
| `preload` after a partial `select` | `"preload is not supported after a partial select"` |
| `joins`, `left_joins`, `preload`, `where.missing` or `where.associated` with a String (or, on a bound model, any name) the model declares no association by; a literal Symbol does not compile | `"User has no association :postz. Associations: profile, posts"` |
| A scope called with the wrong arguments or returning a non-query | `"Scope 'active' expects no arguments ..."`; a scope body that raises another error gives a `ScopeError` (see [Active Record errors](#active-record-errors)) |
| `contains`, `starts_with` or `ends_with` with a NUL in the text, when the condition is built | `"LIKE text must not contain NUL: SQLite would end the pattern there"` |
| `CQL::Schema.new(..., source:)` with a source bound to another adapter | `"the connection source speaks ..."` |
| Native PostgreSQL driver: unsupported `sslmode`, libpq-only options, `sslrootcert` without `verify-full`, `sslcert` without `sslkey` or an unreadable one, non-numeric pool options | `"the sslpassword option is not supported by this driver"`, `"sslkey /certs/client.key is not a readable file"` |
| A composite-key model: `primary_key_column`, `ids`, `cache_version`, `cql_column(:id)`, `after_cursor` / `before_cursor`; `create!` from attributes without every key column; a key tuple of the wrong size | `"OrderLine has a composite primary key: use primary_key_columns"`, `"OrderLine.create! needs every primary key column, missing line"` |
| Native PostgreSQL driver: a `pool_reset` other than `discard_all`; `pool_reset` on a URL opened through crystal-db (`DB.open`, a `CQL::Schema` without a source) | ``"pool_reset must be discard_all, got "reset_all""``, `"pool_reset needs the engine's pool, as crystal-db's cannot reset a returned connection: use CQL::Postgres::EngineSource or AsyncEngine"` |

## Compile-time errors

The compiler stops with these messages; there is no runtime class.

| Message starts with | Cause |
| :--- | :--- |
| `CQL belongs_to error in Post:` | Name or foreign key not a symbol literal; foreign key getter missing; key type differs from the target primary key type |
| `CQL has_many error in User:` | Name or `foreign_key` not a symbol literal; unsupported `dependent` (allowed: `destroy delete_all nullify restrict_with_error`); target lacks the key; key type mismatch |
| `CQL has_one error in User:` | Unsupported `dependent` (allowed: `destroy delete nullify`) |
| `CQL many_to_many error in Post:` | Unsupported `dependent` (allowed: `destroy delete_all nullify`); `autosave:` other than `true` or `false` |
| `CQL association error in User:` | The target model type does not exist |
| `CQL has_many error in Order:` (or `has_one`, `belongs_to`, `many_to_many`) `... has a composite primary key, and associations do not support composite keys yet` | An association declared on a composite-key model or pointing to one. Read the related rows with `where(...)` |
| `db_context for OrderLine: ...` | A composite `primary_key:` with fewer than two symbols ("needs at least two columns"), a `Model(...)` type that is not a tuple of one type per column ("needs Model({T, T}) with one type per column"), or `Model({...})` with a single `primary_key: :a` ("is a composite key: give primary_key: [...] with one column per type") |
| `CQL has_many error ...: foreign key ... is the primary key of ...` | Shared primary keys are not supported |
| `CQL validation error in User:` | Unsupported predicate; `validate` on an unknown attribute; missing `confirmation` target |
| `CQL order_by: User has no column` | `order_by` with an unknown column |
| `CQL: User has no column` | A keyword key that is not a column of the model. Filters (`where`, `where.not`, `find_by`, `find_by!`, `find_sole_by`, `exists?`, `rewhere`, `update_all`, `update_counters`, `find_or_initialize_by`, `find_or_create_by`, `create_or_find_by`, `Model.update!(id, ...)`, `delete_by!`, `force_delete_by!`, an association's `find` and `find_by`) take stored columns and `id`; qualify a joined table's column (`"posts.title":`) or use the Hash form, which is not checked (a statement on the model's table alone, such as `update_all` or `delete_by!`, names only the Hash form). Writes (`create_with`, `build`, `create!`, `record.update!`) also take a property the database does not store (`@[DB::Field(ignore: true)]` with a setter) |
| `CQL: cannot compare a String column with an integer` | A typed `where { }` comparison with the wrong value type |
| `CQL: Symbol cannot be bound as a SQL parameter` | A raw fragment value that is not a `DB::Any` type, as in `where("name = ?", :admin)` |
| `CQL store_accessor error in User` | `store_accessor` declared before its property ("has no property yet"), an accessor of an unsupported type, a non-nilable accessor without a default, or an accessor named like a method or another accessor, its parent's included ("is already a method"). Declare the property first; use `String`, `Int32`, `Int64`, `Float64`, `Bool` or `JSON::Any`, optionally nilable; give a default; rename the accessor |
| `CQL accepts_nested_attributes_for error in User` | The association is not a `has_many ..., autosave: true` declared before it (a `many_to_many` is refused too), or `allow_destroy:` is not `true` or `false`. Declare `has_many :posts, Post, autosave: true` above it |
| `CQL normalizes error in User` | `normalizes :email` declared before `property email` ("has no setter yet"). Move `normalizes` below the property. "is normalized twice": two `normalizes` for one attribute in a class; keep one |
| `CQL inheritance_column error in Animal` | A model that calls `single_table_inheritance` declares no property for the column and code saves it. Add `property type : String?` (or the column it names) |
| `undefined constant T::Association` | A literal association name (`joins`, `left_joins`, `preload`, `eager_load`, `where.missing`, `where.associated`) on a relation of a model that has subclasses, as in `Animal.where(...).preload(:owner)`: Crystal finds no enum through such a model. Put the name on the class method (`Animal.preload(:owner).where(...)`, checked when the program compiles) or pass a String (`preload("owner")`, checked when it runs). A subclass's relations take literals |

## Defined, not raised by CQL

These `CQL::` classes are defined, and some are rescued, but nothing in CQL raises them: `RecordNotFoundError`, `ValidationError` (not the Active Record one above), `ConnectionError`, `QueryError`, `TransactionError`, `MigrationError` itself (its subclass `IrreversibleMigration` is raised), `AttributeError`, `PersistenceError`, `CallbackError`, `Schema::VersionConflictError` and `Schema::ConnectionError`.

## See Also

- [Fix Connection Errors](../how-to/troubleshooting/connection-errors.md)
- [Fix Migration Errors](../how-to/troubleshooting/migration-errors.md)
- [Fix Schema Mapping Errors](../how-to/troubleshooting/schema-mapping-errors.md)
- [Fix Validation Errors](../how-to/troubleshooting/validation-errors.md)
- [Database Support](database-support.md)
- [Configuration Reference](configuration.md)
