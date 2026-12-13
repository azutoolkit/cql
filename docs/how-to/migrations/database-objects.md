---
description: "Create views and materialized views in a migration that can roll itself back."
---

# Create Views and Other Database Objects

## Create a View

```crystal
class CreateActiveUsers < CQL::Migration(20250301090000)
  def change
    create_view :active_users, "SELECT id, name FROM users WHERE active"
  end
end
```

Rolling back drops the view. The query is SQL you write, and it goes into the statement as it is: never build it
from user input. A `CQL::Query` is accepted when it binds no value, since a view cannot hold a bound value:

```crystal
create_view :user_names, AppDB.query.from(:users).select(:name)
# CREATE VIEW user_names AS SELECT users.name FROM users
```

## Drop or Replace a View

```crystal
class DropActiveUsers < CQL::Migration(20250302090000)
  def change
    drop_view :active_users, "SELECT id, name FROM users WHERE active"
  end
end
```

The query is what the rollback creates the view from. Without it, rolling back raises
`CQL::IrreversibleMigration` before anything runs.

To change a view, say both definitions, so that each direction has one:

```crystal
class ActiveUsersWithEmail < CQL::Migration(20250303090000)
  def change
    drop_view :active_users, "SELECT id, name FROM users WHERE active"
    create_view :active_users, "SELECT id, name, email FROM users WHERE active"
  end
end
```

`create_view :active_users, "...", or_replace: true` redefines the view in one statement (not on SQLite), and
cannot be rolled back: it never saw the definition it replaced.

## Store a View's Rows

PostgreSQL and CockroachDB keep the rows of a materialized view, and read them again when asked:

```crystal
class CreateOrderTotals < CQL::Migration(20250304090000)
  def change
    create_materialized_view :order_totals,
      "SELECT user_id, sum(total) AS total FROM orders GROUP BY user_id"
    reversible do |dir|
      dir.up { execute "CREATE UNIQUE INDEX idx_order_totals_user ON order_totals (user_id)" }
      dir.down { } # the index goes with the view
    end
  end
end

AppDB.refresh_materialized_view :order_totals, concurrently: true
```

`concurrently: true` keeps the view readable while it refreshes; PostgreSQL asks for a unique index on the view.
`with_data: false` creates the view empty, and unreadable until its first refresh. MySQL and SQLite raise
`CQL::MySqlUnsupportedFeatureError` and `CQL::SQLiteUnsupportedFeatureError`.

{% hint style="info" %}
The index is raw SQL because `add_index` works on a table the schema declares, and a view is not one.
{% endhint %}

## Check What the Database Has

```crystal
AppDB.database.view?(:active_users)              # => true
AppDB.database.views.map(&.name)                 # => ["active_users", "order_totals"]
AppDB.database.view(:order_totals).materialized? # => true
```

The schema file declares tables only: the dump names each view in a comment, and
[`structure_dump`](database-tasks.md) carries their definitions (CockroachDB has no structure dump).

## See Also

- [Migration DSL Reference](../../reference/api/migration-dsl.md)
- [Database Introspection Reference](../../reference/api/database-introspection.md)
- [Database Support](../../reference/database-support.md)
- [Rollback Migrations](rollback.md)
