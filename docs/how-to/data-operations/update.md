---
description: "Change one record with save, write columns directly with update!, or update many rows with one statement."
---

# Update Records

## Change Attributes and Save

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
    boolean :retired, default: false
    text :tier, null: true
    timestamp :last_seen_at, null: true
    timestamps
  end
  table :posts do
    primary :id, Int64, auto_increment: true
    text :title
    bigint :user_id
    integer :views_count, default: 0
    integer :views, default: 0
    integer :stock, default: 0
    integer :comments_count, default: 0
    integer :flags, default: 0
    boolean :published, default: false
    boolean :flagged, default: false
    timestamps
  end
end

class User
  include CQL::ActiveRecord::Model(Int64)
  property name : String
  property email : String
  property age : Int32?
  property active : Bool = false
  property status : String = "pending"
  property role : String = "user"
  property retired : Bool = false
  property tier : String?
  property last_seen_at : Time?
  property created_at : Time?
  property updated_at : Time?
  has_many :posts, Post, foreign_key: :user_id

  def initialize(@name : String, @email : String)
  end
end

class Post
  include CQL::ActiveRecord::Model(Int64)
  property title : String
  property user_id : Int64
  property views_count : Int32 = 0
  property views : Int32 = 0
  property stock : Int32 = 0
  property comments_count : Int32 = 0
  property flags : Int32 = 0
  property published : Bool = false
  property flagged : Bool = false
  property created_at : Time?
  property updated_at : Time?
  belongs_to :user, User

  def initialize(@title : String, @user_id : Int64)
  end
end

ids = [1_i64, 2_i64]
a = Post.find!(1)
b = Post.find!(2)
-->

```crystal
user = User.find!(1)
user.name = "Ada Lovelace"
user.save   # => true
# UPDATE users SET name = ?, email = ?, age = ?, active = ?, status = ?, role = ?, created_at = ?, updated_at = ? WHERE users.id = ?

user.updated_at # refreshed by save

post = Post.find!(1)
post.views_count += 1
post.save!
```

`save` validates, runs the save and update callbacks, sets `updated_at` and writes every column. As on create, an
invalid record makes `save` return `false` and `save!` raise:

```crystal
user.email = "invalid"
user.valid?                               # => false
user.errors.map(&.message).join(", ")     # => "is not an email"
user.save                                 # => false; nothing is written
```

## Write Columns Without Validations or Callbacks

```crystal
# Instance: assigns the attributes, then writes every column
user.update!(name: "New Name", email: "new@example.com")  # => user

# Class: writes only the named columns of one row
User.update!(1, name: "Direct Update")                     # => DB::ExecResult
# UPDATE users SET name = ? WHERE users.id = ?

User.update!(1, age: "31")      # CQL::Error: Invalid type for column age: expected Int32, got String
User.update!(1, age: 31_i64)    # CQL::Error: Invalid type ... expected Int32, got Int64
User.update!(1, {:nickname => "x"} of Symbol => DB::Any)  # CQL::UnknownColumnError: Table :users declares no column :nickname ...

user.touch                      # => true; UPDATE users SET updated_at = ? WHERE users.id = ?
User.touch_all([1_i64, 2_i64])  # => 2
```

<!-- docs-check: compile-fail -->
```crystal
User.update!(1, nickname: "x")  # CQL: User has no column `nickname`. ...
```

{% hint style="warning" %}
`update!` skips validations and callbacks, and neither form refreshes `updated_at`. `update!(email: "bad")` stores the bad value; use `save` when the model's rules must hold.
{% endhint %}

`save`, `save!` and `update!` of a saved record, and `User.update!(1, ...)`, raise `CQL::RecordNotFound` when no row
has the record's key (another statement deleted it, or its insert rolled back) instead of returning as if written;
rescue it where a concurrent delete is expected. An `UPDATE` that reports 0 rows (MySQL counts changed rows) is
checked with a locking lookup of the row first, best effort outside a transaction. With dirty tracking, a record with
no changes sends no `UPDATE`, so a deleted row goes unnoticed.

## Change a Few Columns in Place

`update_columns` sets the given columns on the record and writes those columns, and only those, to its row: no
validations, callbacks, timestamps or optimistic lock. `increment`, `decrement` and `toggle` change a number or a
flag in memory; their `!` forms also write it, a counter in one statement that adds to the stored value, so
concurrent increments all count:

```crystal
user.update_columns(name: "Ada", last_seen_at: Time.utc) # UPDATE users SET name = ?, last_seen_at = ? WHERE users.id = ?
user.update_column(:name, "Ada")
post.increment!(:views)                                 # UPDATE posts SET views = COALESCE(views, 0) + ? WHERE posts.id = ?
post.decrement!(:stock, by: 2)
post.toggle!(:published)                                # writes the new value; toggle! runs no callbacks
post.increment(:views).views                            # in memory only
```

They raise for a record that is not saved, `CQL::RecordNotFound` when its row is gone, `CQL::UnknownColumnError` for
an attribute that is not a column, and `ArgumentError` for an attribute of another type (`increment(:title)`); the
`!` forms then leave the record as it was. As with `attributes`, a value of another type than the attribute's is not
assigned (`update_columns(views: "x")` writes the current views). The keys of `update_columns(name: ...)` are checked when the program
compiles, the names given to the others when the call runs. With dirty tracking, the written columns count as saved.

## Update Many Rows

```crystal
AppDB.update.table(:users).set(active: false).where(role: "guest").commit.rows_affected  # => rows changed (Int64)
# UPDATE users SET active = ? WHERE users.role = ?

AppDB.update.table(:users).set(active: false).where { users.age > 100 }.commit
# UPDATE users SET active = ? WHERE users.age > ?
```

One statement, no validations, no callbacks, no `updated_at`. Each returns a `DB::ExecResult`.

On a model or a relation, `update_all` takes keyword values and changes only the rows the query selects (a
soft-deletable model skips deleted rows), again with no validations, callbacks or `updated_at`; it returns how many
rows changed (`Int64`):

```crystal
User.where(role: "guest").update_all(active: false)          # => 3
User.where { age > 65 }.update_all(retired: true)            # => 12
User.order_by(created_at: :asc).limit(100).update_all(tier: "early")
User.joins(:posts) { posts.flagged == true }.update_all(active: false)
user.posts.update_all(published: false)                       # the user's posts only
User.update_all(active: true)                                 # every row the model's query selects
```

It reads the selected keys through the relation (conditions, joins, order, limit), then updates by key and by the
relation's conditions, so a row another transaction changed in between, so that it no longer matches, is not written
or counted: of two workers that run `Job.where(state: "ready").limit(10).update_all(state: "taken")`, each row counts
for one. `update_counters` does the same, and so does `delete_all` on a model [without destroy callbacks or
`dependent:`](delete.md#delete-the-rows-a-query-matches). Joins, sub-queries and raw SQL cannot be repeated in the
`UPDATE`: there the rows are read `FOR UPDATE` in one transaction with it, on databases with row locks. SQLite, a
sharded schema, and a query with an outer join, `DISTINCT`, `GROUP BY`, a CTE or a sub-query in `FROM` read those
without a lock. It sends one `UPDATE` per chunk of keys that fits the bind limit; each chunk is its own statement, so
wrap the call in `User.transaction { ... }` for all or nothing. Values are `DB::Any` (pass a UUID as `.to_s`). A
column the table does not declare raises `CQL::UnknownColumnError` even when no row is selected, and setting the
primary key raises `ArgumentError`. A soft-deletable model's query skips deleted rows, so `Post.update_all(...)`
leaves them alone; an association does not filter them (add `where(deleted_at: nil)`). The update goes by the keys
read: a row inserted in between is not changed, and one read without a lock and changed in between is updated even if
it no longer matches. Run it in a transaction at a stricter isolation level when that matters.

## Increment Counters

`update_counters` adds to columns in the database (`views = COALESCE(views, 0) + ?`), so two processes incrementing
at once both count; a NULL counts as 0 and a negative amount subtracts. Like `update_all`, it skips validations,
callbacks and timestamps, selects rows the same way, and returns how many changed. Records already loaded keep
their old value until `reload!`; a table's version column (optimistic locking) goes up by one, so saving such a stale
record raises instead of writing the old counts back. Each row is changed atomically, but the relation's conditions
are not checked again in the `UPDATE` (`where("stock > 0").update_counters(stock: -1)` can still go below zero under
concurrency), and only number columns are accepted:

```crystal
Post.update_counters(post.id!, comments_count: 1)                # one key, or an array of keys
Post.where(id: ids).update_counters(views: 1, flags: -1)        # the rows a relation selects
Post.increment_counter(:views, post.id!)                        # by: 1 unless given
Post.decrement_counter(:stock, [a.id!, b.id!], by: 2)
AppDB.update.table(:posts).increment(views: 1).where(id: 7).commit # on CQL::Update
```

## Update Only Changed Columns

With `include CQL::ActiveRecord::DirtyTracking`, `save` writes only the changed columns plus `updated_at`, and no `UPDATE` when nothing changed; see [Track Changes and Update Only Changed Columns](../models/dirty-tracking.md).

For read-modify-write updates that race, such as the `views_count` increment above, add a lock version column; see
[Add Optimistic Locking](../models/optimistic-locking.md).

## See Also

- [Create Records](create.md)
- [Delete Records](delete.md)
- [Use Transactions](transactions.md)
- [Track Changes and Update Only Changed Columns](../models/dirty-tracking.md)
- [Add Optimistic Locking](../models/optimistic-locking.md)
- [Add Validations](../models/add-validations.md)
