---
description: "Undo applied migrations: the newest one, several, or everything newer than a version."
---

# Rollback Migrations

## Roll Back the Newest Migrations

<!-- docs-check: setup
migrator = AppDB.migrator
-->

```crystal
migrator.applied_migrations.map(&.version).sort  # => [1, 2, 3, 4, 5]

migrator.rollback     # reverts 5         -> [1, 2, 3, 4]
migrator.rollback(2)  # reverts 4, then 3 -> [1, 2]
```

`rollback(n)` and `down(n)` revert the `n` newest *applied* migrations, highest version first; pending migrations do
not count. Each call runs in one transaction on SQLite and PostgreSQL, statement by statement on MySQL and CockroachDB,
and prints the reverted ones.

## Roll Back to a Version

```crystal
migrator.down_to(2_i64)   # reverts every applied migration newer than 2; 2 stays applied
migrator.down_to(42_i64)  # raises CQL::Migrator::Error: No migration with version 42
```

## Know What the Built-in Calls Revert

| Call | Reverts |
| :--- | :--- |
| `migrator.rollback` | the newest applied migration (`down(1)`) |
| `migrator.rollback(n)`, `migrator.down(n)` | the `n` newest applied migrations |
| `migrator.down_to(v)` | every applied migration newer than `v`; raises `CQL::Migrator::Error` if no migration has version `v` |
| `migrator.down` | every applied migration |
| `migrator.redo` | `rollback`, then the same migration up again; other pending migrations stay pending, older ones included |

Each of these raises `CQL::Migrator::Error` when an applied version newer than the oldest one it would revert has no loaded migration class, instead of reverting the migration beneath it: require the class, or delete its row from the migrations table if the migration is gone for good.

## Add a Rollback Command

```crystal
# src/migrate.cr (see Run Migrations)
case ARGV[0]?
when "up"       then migrator.up
when "rollback" then migrator.rollback
when "version"  then puts migrator.applied_migrations.max_of?(&.version) || 0
else                 abort "Usage: crystal src/migrate.cr up|rollback|version"
end
```

```bash
crystal src/migrate.cr rollback
crystal src/migrate.cr version   # 4
```

A `down` that runs in a new process needs the tables it touches, and the columns `rename_column` renames, declared on
the schema; `remove_column` emits its `DROP COLUMN` either way. See
[Create a Migration](create-migration.md#write-a-migration-with-up-and-down).

The rollback of a `change` reads the schema the same way, as the migration left it: see
[Migration verbs](../../reference/api/migration-dsl.md#migration-verbs) for the one case it cannot resolve.

## Undo an Earlier Migration in a New One

Once a migration has run in production, take it back with a new migration, not by editing or deleting the old
one. `revert` undoes a whole migration, or the changes written in its block:

<!-- docs-check: setup
class CreateTags < CQL::Migration(8)
  def change
    create_table :tags do
      primary :id, Int64, auto_increment: true
      text :name
    end
  end
end
-->

{% code title="db/migrations/009_remove_tags.cr" %}
```crystal
class RemoveTags < CQL::Migration(9)
  def change
    revert CreateTags          # runs CreateTags backwards

    revert do                  # undoes only this change of an earlier migration
      add_index :posts, :title
    end
  end
end
```
{% endcode %}

Applying `RemoveTags` drops what `CreateTags` created and the index; rolling it back applies `CreateTags` again
and adds the index. The class given to `revert` must be loaded, so keep the file of the migration you revert.
The reverted changes run in the transaction of the migration that holds the `revert`: if one of them is a
concurrent index change, give that migration `disable_ddl_transaction!`.

## Handle Irreversible Migrations

A migration written with `change` raises `CQL::IrreversibleMigration` on rollback when one of its changes cannot be
undone (see [Inverses](../../reference/api/migration-dsl.md#inverses)); nothing has run at that point. With `up` and
`down`, the `down` raises:

{% code title="db/migrations/006_drop_legacy_users.cr" %}
```crystal
class DropLegacyUsers < CQL::Migration(6)
  def up
    schema.exec("DROP TABLE legacy_users")
  end

  def down
    raise "Cannot rollback: table was dropped with data"
  end
end
```
{% endcode %}

```crystal
begin
  migrator.down_to(4_i64)
rescue ex
  puts "Rollback failed: #{ex.message}"  # 5 and 6 both stay applied on SQLite and PostgreSQL
end
```

## Refresh a Development Database

```crystal
migrator.down   # every applied migration
migrator.up
```

{% hint style="danger" %}
`migrator.down` without an argument reverts every applied migration and drops their data.
{% endhint %}

## See Also

- [Run Migrations](run-migrations.md)
- [Create a Migration](create-migration.md)
- [Fix Migration Errors](../troubleshooting/migration-errors.md)
- [Migration DSL Reference](../../reference/api/migration-dsl.md)
