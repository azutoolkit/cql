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

<!-- docs-check: setup
class CreateUserNames < CQL::Migration(20250301090001)
  def change
-->

```crystal
create_view :user_names, AppDB.query.from(:users).select(:name)
# CREATE VIEW user_names AS SELECT users.name FROM users
```

<!-- docs-check: setup
  end
end
-->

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

## Create an Enum Type

PostgreSQL and CockroachDB keep a list of allowed values as a type of its own, which several columns can share.

```crystal
class AddMood < CQL::Migration(20260103)
  def change
    create_enum :mood, %w[sad ok happy]
    add_column :users, :mood, String, enum_type: :mood, null: true
    rename_enum_value :mood, from: "ok", to: "fine"
  end
end
```

In a table block the column is `enum_column :mood, type: :mood`. Queries and models read and write it as a
`String`. Rolling back renames the value back, drops the column and drops the type. `drop_enum :mood` reverses
only with its values: `drop_enum :mood, %w[sad fine happy]`.

`add_enum_value :mood, "great", after: "happy"` adds a value, and cannot be rolled back: PostgreSQL has no
statement that removes one. Put it in a migration of its own, since the new value cannot be used before the
transaction that added it commits.

{% hint style="info" %}
MySQL and SQLite have no enum types and raise. There, and wherever one schema file serves several databases,
use `enum_column :mood, values: %w[sad ok happy]`: `ENUM(...)` on MySQL, a check constraint elsewhere.
{% endhint %}

## Enable an Extension, Create a Schema

```crystal
class PrepareDatabase < CQL::Migration(20260104)
  def change
    enable_extension "pgcrypto"
    create_schema :audit
    create_enum "audit.level", %w[low high]
  end
end
```

`enable_extension` leaves an extension that is already enabled alone. Rolling back disables it, also when it
was enabled before the migration ran. PostgreSQL asks for a superuser, or an extension it marks as trusted. Extensions
are PostgreSQL's; CockroachDB, MySQL and SQLite raise. `create_schema` makes a namespace on PostgreSQL and
CockroachDB. Views and enum types go into it by their qualified name; tables do not yet, so reach a table of
another namespace by setting the connection's `search_path`. `disable_extension` and `drop_schema` write no
`CASCADE`: the database refuses while something still uses the extension or lives in the namespace.

## Add a Generated Column

```crystal
class AddLineTotal < CQL::Migration(20260105)
  def change
    add_column :lines, :total, Int32, generated: "price * quantity", stored: false
  end
end
```

The database computes `total` from the row's other columns. In a table block it is
`integer :total, generated: "price * quantity"`. A stored column (the default) keeps its value in the row; a
virtual one (`stored: false`) computes it when read. PostgreSQL has stored columns only, and SQLite adds only
virtual ones to a table that exists, so the migration above runs on SQLite, MySQL and CockroachDB, and on
PostgreSQL without `stored: false`.

A model reads the column through a nilable property and never writes it: `save`, `create!(record)` and
`update!` leave it out of the statement.

```crystal
class Line
  include CQL::ActiveRecord::Model(Int64)
  db_context AppDB, :lines

  property id : Int64?
  property price : Int32
  property quantity : Int32
  property total : Int32?

  def initialize(@price : Int32, @quantity : Int32)
  end
end

line = Line.new(3, 4)
line.save!
line.total         # => nil: the record has not read what the database computed
line.reload!.total # => 12
```

{% hint style="info" %}
A statement that names the column to write, such as `Line.update!(id, total: 5)` or
`AppDB.update.table(:lines).set(total: 5)`, raises `ArgumentError` before it reaches the database. Assigning
the property on a record (`line.total = 5`, `line.update!(total: 5)`) is not an error: the value is not sent.
{% endhint %}

## Check What the Database Has

```crystal
AppDB.database.view?(:active_users)              # => true
AppDB.database.views.map(&.name)                 # => ["active_users", "order_totals"]
AppDB.database.view(:order_totals).materialized? # => true
AppDB.database.enums.map { |type| {type.name, type.values} } # => [{"mood", ["sad", "fine", "happy"]}]
AppDB.database.table(:lines).column(:total).try(&.generated) # => "price * quantity"
AppDB.database.extension?("pgcrypto")            # => true
AppDB.database.schemas                           # => ["audit", "public"]
```

The schema file declares tables only: the dump names each view, enum type and extension in a comment, and
[`structure_dump`](database-tasks.md) carries their definitions (CockroachDB has no structure dump).

## See Also

- [Migration DSL Reference](../../reference/api/migration-dsl.md)
- [Database Introspection Reference](../../reference/api/database-introspection.md)
- [Database Support](../../reference/database-support.md)
- [Rollback Migrations](rollback.md)
