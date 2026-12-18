---
description: "Insert rows with save, create! or insert_all, and know which of them validate."
---

# Create Records

## Build and Save

<!-- docs-check: setup
require "cql"
require "sqlite3"

AppDB = CQL::Schema.define(:app_db, adapter: CQL::Adapter::SQLite, uri: "sqlite3://./app.db") do
  table :users do
    primary :id, Int64, auto_increment: true
    text :name
    text :email
    integer :age, null: true
    boolean :active, default: false
    text :status, default: "pending"
    text :role, default: "user"
    timestamps
  end
  table :posts do
    primary :id, Int64, auto_increment: true
    text :title
    text :body
    bigint :user_id
    timestamps
  end
end

class User
  include CQL::ActiveRecord::Model(Int64)
  db_context AppDB, :users
  property name : String
  property email : String
  property age : Int32?
  property active : Bool = false
  property status : String = "pending"
  property role : String = "user"
  property created_at : Time?
  property updated_at : Time?

  def initialize(@name : String, @email : String)
  end
end

class Post
  include CQL::ActiveRecord::Model(Int64)
  db_context AppDB, :posts
  property title : String
  property body : String
  property user_id : Int64
  property created_at : Time?
  property updated_at : Time?
  belongs_to :user, User

  def initialize(@title : String, @body : String, @user_id : Int64)
  end
end

rows = [{name: "Carol", email: "carol@example.com"}]
-->

```crystal
user = User.new("Ada", "ada@example.com")
user.save        # => true
# INSERT INTO users (name, email, age, active, status, role, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?)
user.id          # => 1
user.persisted?  # => true
user.created_at  # set by save, like updated_at
```

`save` runs the validations and the `before_*` / `after_*` callbacks, then writes every property that is a column.

## Handle an Invalid Record

```crystal
user = User.new("", "not-an-email")

# save returns false for an invalid record and writes nothing
unless user.save
  user.errors.each { |error| puts "#{error.field}: #{error.message}" }
  # name: name must be present
  # email: email must match the pattern /@/
end

# save! raises instead
begin
  user.save!
rescue ex : CQL::RecordInvalid
  ex.error_fields # => [:name, :email]
end
```

| Outcome | `save` | `save!` |
| :--- | :--- | :--- |
| Saved | `true` | `true` |
| Invalid | `false` | raises `ValidationError` (a `CQL::RecordInvalid`) |
| A callback returned `false` | `false` | raises `CQL::RecordNotSaved` |

## Create in One Step

```crystal
user = User.create!(name: "Grace", email: "grace@example.com")
# INSERT INTO users (name, email) VALUES (?, ?)
# SELECT users.id, users.name, ... FROM users WHERE users.id = ? LIMIT ?
user.id      # => 2
user.status  # => "pending", the schema's column default
user.role    # => "user"
user.created_at # the timestamps column default

# Finds the row, or creates it
User.find_or_create_by(email: "ada@example.com")
```

<!-- docs-check: compile-fail -->
```crystal
User.create!(name: "Linus", email: "l@example.com", nickname: "x") # CQL: User has no column `nickname`. ...
```

`create!` returns the row as stored. PostgreSQL and CockroachDB get it from `INSERT ... RETURNING`; SQLite and MySQL
read it back by id. A model with its own `self.query` (a tenant filter, a soft-delete scope) reads it back through
that scope, so a row outside the scope makes `create!` raise `DB::NoResultsError` after inserting.

## Find the First Record or Create One

```crystal
# The relation's first record, or a new one from its equality conditions and the arguments, saved with `save`
admin = User.where(role: "admin").first_or_create(name: "Root", email: "root@example.com")
admin.persisted? # => false when the validations failed: check admin.errors

User.where(role: "admin").first_or_create!(name: "Root", email: "root@example.com") # save!: raises when invalid
User.where(role: "admin").first_or_initialize(name: "Root")                         # built, not saved

# A block sets up a newly built record before it is saved; a found record is not yielded
User.where(role: "admin").first_or_create! do |user|
  user.name = "Root"
  user.email = "root@example.com"
end

User.where(role: "admin").build(name: "Root") { |user| user.email = "root@example.com" }
```

`first_or_create` and `first_or_create!` run validations and callbacks, as `save` does. Two callers can both miss and both insert: use `create_or_find_by` with a unique index for that. A block works for a class model only: for a struct the block gets a copy, so compilation fails and says so.

{% hint style="danger" %}
`User.create!(**fields)`, `find_or_create_by` and `create_or_find_by` run no validations and no callbacks: `User.create!(name: "", email: "nope")` inserts the row. Use `User.new(...).save` (or `find_or_initialize_by` then `save`) when the rules must hold.
{% endhint %}

## Create Related Records

```crystal
author = User.find_by!(email: "ada@example.com")
post = Post.create!(title: "My First Post", body: "Hello", user_id: author.id!)
post.user.try(&.name) # => "Ada"
```

## Insert Many Rows at Once

```crystal
User.insert_all([
  {name: "Alice", email: "alice@example.com"},
  {name: "Bob", email: "bob@example.com"},
]) # => 2
# INSERT INTO users (name, email, created_at, updated_at) VALUES (?, ?, ?, ?), (?, ?, ?, ?)

User.insert_all(rows, batch_size: 200)            # rows per statement; at most max_bind_params / columns
                                                  # (max_bind_params: 999 on SQLite, 32767 elsewhere)
User.insert_all([{name: "X", nickname: "y"}])     # ArgumentError: Unknown columns for users: nickname

# Rows that match on email update instead of failing
User.upsert_all([{email: "alice@example.com", name: "Alice L."}], on_conflict: :email)
```

No validations or callbacks run and no records come back. Missing timestamps get the current time, and UUID or ULID
keys get ids. Unknown columns, rows with different keys or a bad `batch_size` raise `ArgumentError` before anything
is inserted. Several statements run in one transaction.

[Upsert Records](upsert.md) covers `upsert_all` options.

## Read Columns Back From Your Own Insert

```crystal
# PostgreSQL and CockroachDB
# INSERT INTO users (name) VALUES ($1) RETURNING users.id, users.name
id, name = AppDB.insert.into(:users).values(name: "Ada").back(:id, :name).get!({Int64, String})
```

`get(as:)` returns `nil` when `on_conflict(...).do_nothing` skips the row; `get!` raises `DB::NoResultsError`
instead. Without `back` both raise `ArgumentError`, and on SQLite and MySQL `CQL::DialectError`, before anything is
inserted.

## See Also

- [Update Records](update.md)
- [Delete Records](delete.md)
- [Use Transactions](transactions.md)
- [Add Validations](../models/add-validations.md)
- [Use Callbacks](../models/use-callbacks.md)
- [Upsert Records](upsert.md)
