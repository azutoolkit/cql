---
description: "Declare indexes with a new table, add them to existing tables in migrations, and check that queries use them."
---

# Create Indexes

## Declare Indexes With the Table

{% code title="db/migrations/004_create_accounts.cr" %}
```crystal
class CreateAccounts < CQL::Migration(4)
  def up
    accounts.create!
  end

  def down
    accounts.drop!
  end

  private def accounts : CQL::Table
    schema.table :accounts do
      primary :id, Int64
      column :email, String, index: true
      column :name, String
      column :status, String
      index [:name, :status], unique: true
      index [:status], name: "idx_accounts_by_status"
    end
  end
end
```
{% endcode %}

```sql
-- table.create! and schema.build run, after CREATE TABLE IF NOT EXISTS accounts (...):
CREATE INDEX IF NOT EXISTS idx_accounts_email ON accounts (email)
CREATE UNIQUE INDEX IF NOT EXISTS idx_accounts_name_status ON accounts (name, status)
CREATE INDEX IF NOT EXISTS idx_accounts_by_status ON accounts (status)
-- MySQL has no IF NOT EXISTS for indexes: CREATE INDEX idx_accounts_email ON accounts (email)
```

- Without `name:`, an index is named after its table and columns, as `idx_accounts_name_status` above. A name longer
  than 63 characters raises `ArgumentError`; pass a shorter `name:`.
- `IF NOT EXISTS` makes a second `create!` safe on SQLite, PostgreSQL and CockroachDB. On MySQL it fails with a
  duplicate key name error.
- SQLite and PostgreSQL share index names across the whole schema, so a second table that reuses an explicit `name:`
  silently gets no index. Keep names unique.

## Add Indexes to an Existing Table

{% code title="db/migrations/005_add_user_indexes.cr" %}
```crystal
class AddUserIndexes < CQL::Migration(5)
  def up
    schema.alter :users do
      add_index :email, unique: true            # CREATE UNIQUE INDEX idx_users_email ON users (email)
      add_index [:status, :created_at], name: "idx_users_status_created"   # composite: filter on status, sort by created_at
      add_index :deleted_at                # SoftDeletable filters on deleted_at
    end

    schema.alter :posts do
      add_index :user_id                      # foreign keys: joins and preload
      add_index [:user_id, :published], name: "idx_posts_user_published"
    end
  end

  def down
    schema.alter :users do
      remove_index :email          # DROP INDEX IF EXISTS idx_users_email (MySQL: DROP INDEX idx_users_email ON users)
      remove_index name: "idx_users_status_created"
      remove_index :deleted_at
    end

    schema.alter :posts do
      remove_index :user_id
      remove_index name: "idx_posts_user_published"
    end
  end
end
```
{% endcode %}

`add_index` names the index `idx_<table>_<columns>` unless you pass `name:`, and `remove_index` with the same columns
drops that name. It emits no `IF NOT EXISTS`, so running it again fails
(`index idx_users_email already exists` on SQLite). A unique index also rejects duplicate rows:
`UNIQUE constraint failed: users.email`. The table must be declared on the schema, or `schema.alter` raises
`CQL::Schema::Error`.

## Index Some Rows, or an Expression

{% code title="db/migrations/006_add_live_email_index.cr" %}
```crystal
class AddLiveEmailIndex < CQL::Migration(6)
  def change
    change_table :users do
      # one live account per email; deleted rows are not in the index
      add_index :email, unique: true, where: "deleted_at IS NULL"
      # serves WHERE lower(email) = ?; an expression needs a name
      add_index "lower(email)", name: "idx_users_lower_email"
    end
  end
end
```
{% endcode %}

The same options work on `index` in a table block. A partial index (`where:`) exists on SQLite, PostgreSQL and
CockroachDB; MySQL raises `CQL::MySqlUnsupportedFeatureError`. The condition and the expression are sent as written,
so keep user input out of them. Rolling the migration back drops both indexes.

## Build an Index Without Blocking Writes

On PostgreSQL a plain `CREATE INDEX` blocks writes to the table until it is done. `concurrently: true` builds it
while writes go on. PostgreSQL refuses that inside a transaction, so the migration opts out of its DDL transaction:

{% code title="db/migrations/007_add_orders_customer_index.cr" %}
```crystal
class AddOrdersCustomerIndex < CQL::Migration(7)
  disable_ddl_transaction!

  def change
    add_index :orders, :customer_id, concurrently: true
  end
end
```
{% endcode %}

Without `disable_ddl_transaction!` the migration raises `CQL::DialectError` before anything is sent. Rolling back
drops the index with `DROP INDEX CONCURRENTLY`. If the build fails (a duplicate under a unique index, a cancelled
session), PostgreSQL leaves an invalid index: drop it with `remove_index :customer_id, concurrently: true` and run
again. The other databases ignore the option and build the index their usual way.

## Choose What to Index

| Index | For |
| :--- | :--- |
| Foreign key columns (`user_id`) | `joins`, `preload` and `where(user_id: ...)` |
| Columns in `where` and `order` | filters and sorts on large tables |
| Unique index | uniqueness rules and `upsert_all(on_conflict: ...)` |
| Composite `[a, b]` | filters on `a`, or on `a` and `b`; usually not on `b` alone |

Every index slows inserts and updates a little, so skip columns that queries never filter on.

## Check That a Query Uses the Index

```crystal
puts User.where(email: "john@example.com").query.explain
# SEARCH users USING INDEX idx_users_email (email=?)

puts User.where(active: true).query.explain
# SCAN users   (no index on active: every row is read)
```

## See Also

- [Create a Migration](create-migration.md)
- [Add Columns](add-columns.md)
- [Optimize Queries](../performance/optimize-queries.md)
- [Inspect Queries with to_sql and explain](../querying/explain-and-to-sql.md)
- [Upsert Records](../data-operations/upsert.md)
