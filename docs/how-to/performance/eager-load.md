---
description: "Read records and their associations in one joined query with eager_load, and filter the loaded associations with a condition on the joined table."
---

# Load Associations in One Query With eager_load

## Join the Associations

**`eager_load`** reads the records and their associations in one query. Each association is joined with a `LEFT OUTER JOIN`, and CQL builds the owners and their associated records from the same rows:

<!-- docs-check: setup
require "cql"
require "sqlite3"

AppDB = CQL::Schema.define(:app_db, adapter: CQL::Adapter::SQLite, uri: "sqlite3://./app.db") do
  table :users do
    primary :id, Int64, auto_increment: true
    text :name
    boolean :active, default: false
  end
  table :posts do
    primary :id, Int64, auto_increment: true
    text :title
    boolean :published, default: false
    bigint :user_id
  end
  table :profiles do
    primary :id, Int64, auto_increment: true
    text :bio, null: true
    bigint :user_id
  end
end

class User
  include CQL::ActiveRecord::Model(Int64)
  db_context AppDB, :users
  property name : String
  property active : Bool = false
  has_many :posts, Post, foreign_key: :user_id
  has_one :profile, Profile, foreign_key: :user_id

  def initialize(@name : String)
  end
end

class Post
  include CQL::ActiveRecord::Model(Int64)
  db_context AppDB, :posts
  property title : String
  property published : Bool = false
  property user_id : Int64
  belongs_to :user, User, foreign_key: :user_id

  def initialize(@title : String, @user_id : Int64)
  end
end

class Profile
  include CQL::ActiveRecord::Model(Int64)
  db_context AppDB, :profiles
  property bio : String?
  property user_id : Int64

  def initialize(@user_id : Int64, @bio : String? = nil)
  end
end
-->

```crystal
users = User.eager_load(:posts, :profile).order_by(name: :asc).all
# SELECT users.id, users.name, posts.user_id, posts.id, posts.title, ..., profiles.user_id, profiles.id, ...
# FROM users LEFT JOIN posts ON (posts.user_id = users.id) LEFT JOIN profiles ON (profiles.user_id = users.id)
# ORDER BY users.name ASC

users.each { |user| puts user.posts.size, user.profile.try(&.bio) }  # no query
```

A user without posts gets an empty `posts`, one without a profile gets `nil`. The join carries the associated model's own conditions (its `default_scope`, the soft-delete filter), so the records loaded are those `preload` would load. Records that several owners share, such as one author of many posts, are one instance. `Post.on(binding).eager_load(:user)` reads on a bound model.

## Filter the Loaded Associations

A condition on a joined table decides which owners are read and which associated records they get:

```crystal
users = User.eager_load(:posts).where { posts.published == true }.all
# only users with a published post, each with only its published posts
```

`preload` cannot do this: it reads every associated record of the owners found.

## Limit, First and Find

With a `has_many` (or a `has_one` with several matching rows), a joined row is one owner and one associated record, so a plain `LIMIT` would cut an owner's records short. A limit or an offset (`limit`, `offset`, `first`, `last`, `find`, `find_by`) counts owners instead, with two queries: the first reads the keys of the owners in the window, in the relation's order, and the second reads those owners with their associations.

```crystal
User.eager_load(:posts).order_by(name: :asc).limit(10).all  # 10 users, each with all their posts
```

A `belongs_to` adds at most one row per owner, so its limits stay one query. `count` counts each owner once.

## Choose Between eager_load and preload

| | `eager_load` | `preload` |
|---|---|---|
| Queries | 1 (2 with a `has_many` and a limit) | 1, plus 1 per association and level |
| Condition on the associated table | filters the loaded records | not possible |
| Associations | `belongs_to`, `has_one`, `has_many` | also `through:`, `many_to_many`, nested levels |
| Rows read | owner columns repeated per associated record | each record once |

Two `has_many` joins multiply the rows (20 posts and 10 notes make 200 rows per user); CQL keeps each record once, but the database still sends them. For wide or deep loads, prefer `preload`, or combine both: `User.eager_load(:profile).preload(posts: :comments)`.

{% hint style="info" %}
**Limits.** A name the model does not declare does not compile; a `through:`, `many_to_many`, polymorphic or `cache: false` association raises `ArgumentError` naming `preload`. Each table appears once in a query, so an association whose table is already joined (by `joins`, another `eager_load`, or the model's own table) raises too. `select` may name owner columns (the primary key is always read) but not aliases, aggregates or window functions. `count` counts owners; `sum`, `pluck` and other aggregates see the joined rows. PostgreSQL refuses `lock` beside a `LEFT JOIN`. Records of a `strict_loading` relation make their eager-loaded records strict.
{% endhint %}

## See Also

- [Avoid N+1 Queries](n-plus-one.md)
- [Refuse Lazy Loads With Strict Loading](strict-loading.md)
- [Optimize Queries](optimize-queries.md)
- [Set Up Has Many](../relationships/has-many.md)
