---
description: "Add columns to an existing table with change_table, with defaults, indexes and data backfills."
---

# Add Columns

## Add Nullable Columns

{% code title="db/migrations/005_add_profile_fields_to_users.cr" %}
```crystal
class AddProfileFieldsToUsers < CQL::Migration(5)
  def change
    change_table :users do
      add_column :avatar_url, String, null: true   # ALTER TABLE users ADD COLUMN avatar_url TEXT
      add_column :bio, String, null: true
    end
  end
end
```
{% endcode %}

`add_column` makes nullable columns (`null: true`) unless you pass `null: false`, unlike `column` in a `create_table`
block.

| Option | Effect on the `ADD COLUMN` statement |
| :--- | :--- |
| `null: false` | adds `NOT NULL` |
| `default:` | adds `DEFAULT <value>`, which also fills the existing rows; on SQLite `"CURRENT_TIMESTAMP"` on a `Time` column raises `CQL::SQLiteUnsupportedFeatureError`, so backfill it with `exec` instead |
| `unique: true` | adds `UNIQUE`; SQLite rejects it ("Cannot add a UNIQUE column"), so use `add_index ..., unique: true` |
| `index: true` | runs `CREATE INDEX idx_<table>_<column>` after the column (`UNIQUE` with `unique: true`) |
| `size:` | `VARCHAR(size)` for a `String` column on PostgreSQL, CockroachDB and MySQL; SQLite's `TEXT` has no length |
| `as:` | none: it names the column in selects |

## Add a Column With a Default

{% code title="db/migrations/006_add_active_to_users.cr" %}
```crystal
class AddActiveToUsers < CQL::Migration(6)
  def change
    add_column :users, :active, Bool, default: true, null: false
    # ALTER TABLE users ADD COLUMN active BOOLEAN DEFAULT 1 NOT NULL (SQLite; DEFAULT TRUE on PostgreSQL)
  end
end
```
{% endcode %}

The default fills the rows already in the table, so a `NOT NULL` column can be added to a table with data. When the
value depends on each row, add the column nullable and fill it as in
[Migrate Data in Batches](#migrate-data-in-batches).

## Migrate Data in Batches

{% code title="db/migrations/007_normalize_user_emails.cr" %}
```crystal
class NormalizeUserEmails < CQL::Migration(7)
  BATCH_SIZE = 1000 # a constant you control, never user input

  def up
    loop do
      # MySQL rejects LIMIT inside IN (...): select the ids first there
      result = schema.exec(<<-SQL)
        UPDATE users SET email = LOWER(TRIM(email))
        WHERE id IN (SELECT id FROM users WHERE email <> LOWER(TRIM(email)) LIMIT #{BATCH_SIZE})
        SQL
      break if result.rows_affected == 0
    end

    left = schema.exec_query do |conn|
      conn.scalar("SELECT COUNT(*) FROM users WHERE email <> LOWER(TRIM(email))").as(Int64)
    end
    raise "Data migration incomplete: #{left} emails left" if left > 0
  end

  def down
    raise "Cannot roll back #{self.class.name}: the original emails are gone"
  end
end
```
{% endcode %}

Each `UPDATE` touches at most 1,000 rows, but on SQLite and PostgreSQL every batch still runs in the migration run's one
transaction. If `email` is unique, addresses that differ only in case collide; find them first with
`GROUP BY LOWER(TRIM(email)) HAVING COUNT(*) > 1`.

## Add a Column With a Collation, a Comment or a Timestamp Precision

<!-- docs-check: setup
schema = AppDB
-->

```crystal
schema.alter :users do
  add_column :nickname, String, null: true, collation: "C", comment: "shown in lists"
  add_column :seen_at, Time, null: true, precision: 6
end
# PostgreSQL:
# ALTER TABLE users ADD COLUMN nickname VARCHAR COLLATE "C"
# COMMENT ON COLUMN users.nickname IS 'shown in lists'
# ALTER TABLE users ADD COLUMN seen_at TIMESTAMP(6)
```

Write the collation as the database names it: `"C"` or `"en-US-x-icu"` on PostgreSQL, `utf8mb4_bin` on MySQL, `NOCASE` on SQLite. MySQL keeps the comment in the column definition; SQLite stores neither comments nor a timestamp precision. See [Column options](../../reference/api/migration-dsl.md#column-options).

## Add a Decimal Column

```crystal
schema.alter :products do
  add_column :price, CQL::Decimal, precision: 10, scale: 2, null: false, default: "0"
end
# PostgreSQL: ALTER TABLE products ADD COLUMN price NUMERIC(10, 2) DEFAULT '0' NOT NULL
# MySQL:      ALTER TABLE products ADD COLUMN price DECIMAL(10, 2) DEFAULT '0' NOT NULL
```

`precision` is the number of digits kept in all and `scale` those after the point. Write the default as decimal text. In a table block the same column is `decimal :price, precision: 10, scale: 2`. To read it as a `BigDecimal` in a model, see [Store Exact Decimals](../models/decimals.md).

## Add an Indexed Column

```crystal
schema.alter :users do
  # ADD COLUMN deleted_at TIMESTAMP, for SoftDeletable, then CREATE INDEX idx_users_deleted_at ON users (deleted_at)
  add_column :deleted_at, Time, null: true, index: true
end

schema.alter :posts do
  add_column :slug, String, null: true
  add_index :slug, unique: true  # CREATE UNIQUE INDEX idx_posts_slug ON posts (slug)
end
# down: remove_index :slug, then remove_column :slug
```

## Add Timestamps to an Existing Table

On PostgreSQL and MySQL, `add_timestamps` adds `created_at` and `updated_at`, required and filled with the current time:

```crystal
schema.alter :posts do
  add_timestamps
end
# ALTER TABLE posts ADD COLUMN created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP NOT NULL
# ALTER TABLE posts ADD COLUMN updated_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP NOT NULL
```

SQLite cannot add a column whose default is the current time (`add_timestamps` raises `CQL::SQLiteUnsupportedFeatureError`). Add the columns nullable and fill them:

```crystal
schema.alter :posts do
  add_column :created_at, Time, null: true
  add_column :updated_at, Time, null: true
end
now = Time.utc
schema.update.table(:posts).set(created_at: now, updated_at: now).commit
```

## Add a Foreign Key Column

{% tabs %}
{% tab title="PostgreSQL and MySQL" %}
```crystal
schema.alter :posts do
  add_reference :category, on_delete: :set_null
end
# ALTER TABLE posts ADD COLUMN category_id BIGINT
# CREATE INDEX idx_posts_category_id ON posts (category_id)
# ALTER TABLE posts ADD CONSTRAINT fk_posts_category_id FOREIGN KEY (category_id) REFERENCES categories (id) ON DELETE SET NULL ON UPDATE NO ACTION
```

`add_reference :category` is `add_column :category_id, Int64, null: true`, `add_index :category_id` and `add_foreign_key :category_id, references: :categories` in one line; in a migration's `change`, `add_reference :posts, :category` rolls back by itself. Name the table with `to:` when the plural is irregular (`add_reference :author, to: :people`).
{% endtab %}

{% tab title="SQLite" %}
{% hint style="warning" %}
A foreign key in `schema.alter` raises `CQL::SQLiteUnsupportedFeatureError` while the block's SQL is built, so nothing in that block runs. Add the column and its index alone with `add_reference :category, foreign_key: false`, or recreate the table with the key declared.
{% endhint %}
{% endtab %}
{% endtabs %}

## Remove a Foreign Key Column or the Timestamps

`remove_reference` and `remove_timestamps` take the arguments their `add_` forms take, so a migration's `change` can roll them back:

```crystal
schema.alter :posts do
  remove_reference :category, on_delete: :set_null
  remove_timestamps
end
# ALTER TABLE posts DROP CONSTRAINT fk_posts_category_id
# DROP INDEX IF EXISTS idx_posts_category_id
# ALTER TABLE posts DROP COLUMN category_id
# ALTER TABLE posts DROP COLUMN updated_at
# ALTER TABLE posts DROP COLUMN created_at
```

On SQLite write `remove_reference :category, foreign_key: false`: it has no statement that drops a foreign key, so only a reference added without one can be removed there.

## Add a Reference to Rows of Any Table

A comment that can belong to a post or to a photo keeps the id and the name of what it belongs to. `polymorphic: true` declares both columns and one index on the pair:

```crystal
schema.alter :comments do
  add_reference :commentable, polymorphic: true
end
# ALTER TABLE comments ADD COLUMN commentable_id BIGINT
# ALTER TABLE comments ADD COLUMN commentable_type VARCHAR
# CREATE INDEX idx_comments_commentable_type_commentable_id ON comments (commentable_type, commentable_id)
```

There is no foreign key, because the id points at a different table per row; this also runs on SQLite. In a table block the same is `references :commentable, polymorphic: true`, with both columns required. Models have no polymorphic association yet, so set and query the two columns yourself.

## Change a Default, Nullability or Constraint

On PostgreSQL, CockroachDB and MySQL, `schema.alter` changes these in place:

```crystal
schema.alter :posts do
  change_default :status, to: "draft"            # ALTER COLUMN status SET DEFAULT 'draft'; to: nil drops it
  change_null :status, false, default: "draft"   # fills NULL rows with 'draft', then SET NOT NULL
  add_unique [:author_id, :slug]                 # CONSTRAINT uq_posts_author_id_slug UNIQUE (author_id, slug)
  add_check "views >= 0", name: :views_positive  # not on MySQL
end
# down: remove_check name: :views_positive, remove_unique [:author_id, :slug],
#       change_null :status, true, change_default :status, to: nil
```

`remove_unique` and `remove_check` with the arguments you added them with drop the same names. SQLite changes
none of these on an existing table: each raises `CQL::SQLiteUnsupportedFeatureError`. Use
`add_index ..., unique: true` for uniqueness there, and rebuild the table for the rest. The condition of
`add_check` is SQL you write: never build it from input.

## Use the Column in the Model

```crystal
class User
  include CQL::ActiveRecord::Model(Int64)

  property name : String = ""
  property email : String = ""
  property avatar_url : String?
end

user = User.create!(name: "John", email: "john@example.com", avatar_url: "/avatars/john.png")
user.avatar_url # => "/avatars/john.png"
```

`create!` writes only columns the schema declares, so add the column to your `CQL::Schema.define` block too (with
`auto_sync`, the migrator rewrites the generated schema file for you).

## See Also

- [Create a Migration](create-migration.md)
- [Create Indexes](indexes.md)
- [Implement Soft Deletes](../models/soft-delete.md)
- [Add Optimistic Locking](../models/optimistic-locking.md)
- [Migration DSL Reference](../../reference/api/migration-dsl.md)

## Explicit SQL types and UUIDs

The default String and Time mappings are unchanged. Opt in to PostgreSQL TEXT and TIMESTAMPTZ with `sql_type:` in declarations or ALTER operations:

```crystal
schema.alter :events do
  add_column :payload, String, null: true, sql_type: :text
  change_column :observed_at, Time, sql_type: :timestamptz
  add_column :correlation_id, UUID, null: true
  add_column :due_on, CQL::Date, null: true, sql_type: :date
end
```

`:text` requires String without a size; `:timestamptz` requires Time and PostgreSQL or CockroachDB. `:date` requires Time and declares `DATE` on every database, as `date` does in a table block: `CQL::Date` is another name for `Time`, so `add_column :due_on, CQL::Date` alone adds a timestamp. To roll back a `remove_column` or a `change_column` of a date, say so there too: `remove_column :due_on, CQL::Date, sql_type: :date`, `change_column :due_on, Time, from: Time, from_sql_type: :date`. A column that defaults to the current time loses that default first (`change_default :seen_at, to: nil`): `change_column` refuses to make a date of it. The same option works with `column`, `text`, `timestamp`, `timestamps`, and `primary`. Bound declarations, ALTER rollback metadata, and PostgreSQL schema dumps preserve the option.

UUID columns map to UUID on PostgreSQL/CockroachDB, TEXT on SQLite, and CHAR(36) on MySQL. `primary :id, UUID` defaults to `auto_increment: false`; explicitly enabling identity generation raises before execution.
