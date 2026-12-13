---
description: "Create, set up, seed, reset, dump and load a database from CQL, with destructive tasks refused in production."
---

# Run Database Tasks

## Set Up a Database From Nothing

```crystal
require "cql"

URL = ENV["DATABASE_URL"]

AppDB = CQL::Schema.define(:app, URL, CQL::Adapter::Postgres) do
end

CQL::Database.setup(URL, CQL::Adapter::Postgres) do
  AppDB.seeds { AppDB.exec("INSERT INTO roles (name) VALUES ('admin')") }
  AppDB
end
```

`setup` creates the database when it is missing, applies the pending migrations and, when those were the
database's first, runs the seeds. The block builds the schema *after* the database exists: a schema connects when
it is built, and a constant such as `AppDB` is built the first time it is read, so nothing may read it before the
block does. Run `setup` from one process at a time; when the seeds fail, the migrations stay applied and a later
`setup` does not seed again: call `seed`.

## Seed It

```crystal
AppDB.seeds { AppDB.exec("INSERT INTO plans (name) VALUES ('free')") }
AppDB.seeds { AppDB.exec("INSERT INTO plans (name) VALUES ('team')") }

AppDB.database.seed
```

`seed` runs every registered block, in the order registered, in one transaction: when one raises, none of them
leaves a row. Where the blocks live is yours to choose; require the file before you call `seed`.

## Migrate an Existing Database

```crystal
db = AppDB.database
db.migrate   # the pending migrations: schema.migrator.up
db.setup     # the same, plus the seeds when these were its first migrations; => true when it seeded
```

Both take a `CQL::MigratorConfig` when yours is not the default: `db.migrate(config)`.

## Reset It

```crystal
CQL::Database.reset(URL, CQL::Adapter::Postgres) { AppDB }             # drop, create, migrate, seed
CQL::Database.reset(URL, CQL::Adapter::Postgres, force: true) { AppDB } # also ends the sessions connected to it
```

Run it in a process that has not read `AppDB` yet: a connection opened before the drop keeps PostgreSQL from
dropping the database, and is of no use after it.

## Dump and Load the Structure

```crystal
db = AppDB.database
db.structure_dump("db/structure.sql")   # every table, index and constraint, then the applied migrations

fresh = CQL::Schema.new(:app, URL, CQL::Adapter::Postgres)
fresh.database.structure_load("db/structure.sql")
fresh.migrator.pending_migrations       # => []: the dump recorded what was applied
```

`structure_dump` without a path returns the SQL. Loading gives a new environment the exact structure of the one
that was dumped, without replaying its migrations.

| Database | Dump | Load |
| :--- | :--- | :--- |
| SQLite | the statements in `sqlite_master` | each statement, in one transaction |
| PostgreSQL | `pg_dump --schema-only` | `psql`, stops at the first error, one transaction |
| MySQL | `mysqldump --no-data` | `mysql`; a failed load keeps the statements that ran |
| CockroachDB | raises `CQL::DialectError` | raises `CQL::DialectError` |

{% hint style="warning" %}
A structure file is trusted: `structure_load` runs whatever statements it holds. Load only files you dumped.
{% endhint %}

## Run the Tasks From the Command Line

```crystal
# src/db.cr, after requiring the file that defines AppDB, its migrations and its seeds.
# Run it with: crystal run src/db.cr -- setup
exit CQL::Tasks.run(ARGV, URL, CQL::Adapter::Postgres) { AppDB }
```

| Task | Does |
| :--- | :--- |
| `create`, `drop [--force]` | create or drop the database |
| `setup`, `reset [--force]` | create, migrate and seed; `reset` drops first |
| `migrate`, `rollback [n]`, `redo`, `status` | the migrator's `up`, `rollback(n)`, `redo` and status table |
| `pending` | exit code 1 and the list when a migration is not applied, 0 otherwise: a check for a deploy script or CI |
| `seed` | run the seeds |
| `structure:dump [path]`, `structure:load [path]` | write (replacing the file) or run a structure file (`db/structure.sql`) |
| `help`, or no task | list the tasks |

`run` writes what it did to its `io` (`STDOUT`) and returns the exit code: 0 when the task ran, 1 when it failed
(the message is printed, nothing is raised), 2 for an unknown task or an argument the task does not take, before
anything connects. `pending` also answers 1 when it could not check (`pending failed: ...`, for a database that
is not there or a role that may not create the migrations table, which it creates when missing, as `status`
does): the output tells the two apart. The block is called at most once and only by a task that needs the schema.

## Keep Destructive Tasks Out of Production

```crystal
CQL.configure do |config|
  config.protected_environments = ["production", "staging"]   # default: ["production"]
end

CQL::Database.reset(URL, CQL::Adapter::Postgres) { AppDB }
# raises CQL::ProtectedEnvironmentError when CQL.config.env is protected
```

`drop`, `reset` and `structure_load` are refused; `create`, `setup`, `migrate`, `seed` and `structure_dump` are
not. `CQL_ALLOW_DESTRUCTIVE=1` in the environment lifts the guard for one command.

## See Also

- [Run Migrations](run-migrations.md)
- [Rollback Migrations](rollback.md)
- [Dump and Validate Your Schema](schema-dump-and-validation.md)
- [Database Introspection](../../reference/api/database-introspection.md)
- [Configuration](../../reference/configuration.md)
- [Database Support](../../reference/database-support.md)
