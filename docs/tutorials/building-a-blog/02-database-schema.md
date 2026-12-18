---
description: "Write the four migrations for users, categories, posts and comments, run them, and look at the schema file the migrator generates."
---

# Part 2: Database Schema

**You need:** the project from [Part 1](01-project-setup.md).

## The tables

```text
users                    categories
├── id (PK)              ├── id (PK)
├── username (unique)    ├── name
├── email (unique)       ├── slug (unique)
├── first_name           ├── created_at
├── last_name            └── updated_at
├── active
├── created_at
└── updated_at

posts                    comments
├── id (PK)              ├── id (PK)
├── title                ├── content
├── content              ├── post_id (FK)
├── published            ├── user_id (FK, nullable)
├── views_count          ├── created_at
├── user_id (FK)         └── updated_at
├── category_id (FK, nullable)
├── created_at
└── updated_at
```

{% stepper %}
{% step %}
### Create the users migration

{% code title="migrations/001_create_users.cr" %}
```crystal
class CreateUsers < CQL::Migration(1)
  def change
    create_table :users do
      primary :id, Int64, auto_increment: true
      column :username, String # NOT NULL unless null: true
      column :email, String
      column :first_name, String, null: true
      column :last_name, String, null: true
      column :active, Bool, default: true
      timestamps # created_at and updated_at, defaulting to the current time

      unique [:email] # a table-level UNIQUE (email)
      unique [:username]
    end
  end
end
```
{% endcode %}
{% endstep %}

{% step %}
### Create the categories migration

{% code title="migrations/002_create_categories.cr" %}
```crystal
class CreateCategories < CQL::Migration(2)
  def change
    create_table :categories do
      primary :id, Int64, auto_increment: true
      column :name, String
      column :slug, String # URL-friendly name: "Web Development" -> "web-development"
      timestamps

      unique [:slug]
    end
  end
end
```
{% endcode %}
{% endstep %}

{% step %}
### Create the posts migration

{% code title="migrations/003_create_posts.cr" %}
```crystal
class CreatePosts < CQL::Migration(3)
  def change
    create_table :posts do
      primary :id, Int64, auto_increment: true
      column :title, String
      column :content, String
      column :published, Bool, default: false
      column :views_count, Int64, default: 0_i64
      # Deleting a user deletes their posts; deleting a category keeps its posts with no category
      references :user, on_delete: :cascade
      references :category, null: true, on_delete: :set_null
      timestamps

      index [:published]
    end
  end
end
```
{% endcode %}

`references :user` declares the `user_id` column, its index and its foreign key; `change` is rolled back by dropping the table.
{% endstep %}

{% step %}
### Create the comments migration

{% code title="migrations/004_create_comments.cr" %}
```crystal
class CreateComments < CQL::Migration(4)
  def change
    create_table :comments do
      primary :id, Int64, auto_increment: true
      column :content, String
      # Deleting a post deletes its comments; deleting a user keeps their comments as anonymous
      references :post, on_delete: :cascade
      references :user, null: true, on_delete: :set_null # anonymous comments have no user
      timestamps
    end
  end
end
```
{% endcode %}
{% endstep %}

{% step %}
### Run the migrations

`src/blog_engine.cr` from Part 1 already requires `../migrations/*`, so the setup script runs them:

```bash
crystal src/setup.cr
```

```text
Setting up Blog Engine...
Database connected
Running 4 pending migration(s)...

┌────────┬──────────────────────┬─────────┐
│ Status │ Migration            │ Version │
├────────┼──────────────────────┼─────────┤
│   ✔    │ CreateUsers │       1 │
│   ✔    │ CreateCategories │       2 │
│   ✔    │ CreatePosts │       3 │
│   ✔    │ CreateComments │       4 │
└────────┴──────────────────────┴─────────┘

Migrations complete
Setup complete!
```

CQL's development logger adds timestamped `INFO` and `DEBUG` lines. Run the script again and it prints `Database is up to date`. Migrations run in version order, and each runs once.
{% endstep %}

{% step %}
### Look at the generated schema

With `auto_sync`, the migrator wrote the database's real tables to `src/schemas/app_schema.cr`:

{% code title="src/schemas/app_schema.cr" %}
```crystal
AppSchema = CQL::Schema.define(
  :app_schema,
  adapter: CQL::Adapter::SQLite,
  uri: ENV.fetch("DATABASE_URL", "sqlite3://./db/blog_development.db?foreign_keys=1")) do
  table :cql_schema_migrations do
    # the migrator's own bookkeeping
  end

  table :users do
    primary :id, Int64
    text :username, unique: true
    text :email, unique: true
    text :first_name, null: true
    text :last_name, null: true
    boolean :active, default: "1"
    timestamps
  end

  # categories, posts and comments, with their foreign keys
end
```
{% endcode %}

Your models use `AppSchema` from Part 3: it knows every table, so a program that never runs the migrations can still query them. Keep the file in version control and recompile after each migration.

- SQLite integer keys come back as `Int64`, the type the models declare (`Model(Int64)`).
- The dump holds columns, foreign keys and one-column unique constraints (`unique: true`); other indexes stay in the migrations.
- The file reads `DATABASE_URL` and falls back to the URL it was dumped from, without its password and with only known non-secret query parameters such as `foreign_keys`.
{% endstep %}
{% endstepper %}

## Column types

| Crystal type (helper) | SQLite | PostgreSQL | MySQL |
| :--- | :--- | :--- | :--- |
| `Int32` (`integer`) | `INTEGER` | `INTEGER` | `INT` |
| `Int64` (`bigint`) | `BIGINT` | `BIGINT` | `BIGINT` |
| `String` (`text`, `varchar`) | `TEXT` | `VARCHAR` | `VARCHAR(255)` |
| `Bool` (`boolean`) | `BOOLEAN` | `BOOLEAN` | `TINYINT(1)` |
| `Float64` (`double`) | `DOUBLE` | `DOUBLE PRECISION` | `DOUBLE` |
| `Time` (`timestamp`) | `TIMESTAMP` | `TIMESTAMP` | `DATETIME(3)` |
| `Time` (`date`) | `DATE` | `DATE` | `DATE` |

An auto-increment `primary` key becomes `INTEGER PRIMARY KEY AUTOINCREMENT` on SQLite, `BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY` on PostgreSQL and `BIGINT PRIMARY KEY AUTO_INCREMENT` on MySQL. CockroachDB follows PostgreSQL, except that `Int32` columns are `INT4`.

{% content-ref url="03-models-and-relationships.md" %}
[03-models-and-relationships.md](03-models-and-relationships.md)
{% endcontent-ref %}
