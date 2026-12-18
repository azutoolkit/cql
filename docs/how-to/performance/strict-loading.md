---
description: "Make records refuse to read an association that was not preloaded, so an N+1 query fails in a spec instead of slowing a page."
---

# Refuse Lazy Loads With Strict Loading

## Make a Relation Strict

Records read through a **`strict_loading`** relation raise `CQL::StrictLoadingViolationError` when code reads an association that was not preloaded:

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
    bigint :user_id
  end
  table :profiles do
    primary :id, Int64, auto_increment: true
    text :bio, null: true
    bigint :user_id
  end
  table :audit_entries do
    primary :id, Int64, auto_increment: true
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
posts = Post.strict_loading.all
posts.first.user
# CQL::StrictLoadingViolationError: Post is strict loading, so its :user association must be preloaded
# (preload(:user)) or the record lifted with strict_loading!(false)

posts = Post.strict_loading.preload(user: :profile).all
posts.each { |post| post.user.try(&.profile) }  # preloaded: no query, no error
```

Records that `preload` reads for a strict record are strict too, so a missing level below it raises as well. `strict_loading(false)` reads records lifted, also those of a strict-by-default model; chain calls, `or`, `and` and `merge` keep it. On a bound model use `Post.on(binding).strict_loading`.

## Make One Record or a Whole Model Strict

```crystal
post = Post.find!(1).strict_loading!   # this record only
post.strict_loading?                    # => true
post.strict_loading!(false)             # lifted

class AuditEntry
  include CQL::ActiveRecord::Model(Int64)
  db_context AppDB, :audit_entries
  strict_loading_by_default             # every record, subclasses too
end
```

`strict_loading!(false)` lifts it on one record of a strict-by-default model.

## What Still Runs

```crystal
user = User.strict_loading.find!(1)
user.posts.count          # SELECT COUNT(*): a query you wrote, not a lazy read
user.posts.to_a           # raises: the collection was never loaded
user.posts.reload         # an explicit read, then to_a and each use it
user.delete!              # runs: dependent: strategies read what they delete
```

Only a lazy read is refused: iterating or `to_a` on a collection that was not loaded, and reading a `belongs_to`, `has_one`, `through:` or polymorphic association. A `has_many ..., through:` is a relation, so `first`, `all` and `where(...)` on it are queries and run. A record never saved, and a `belongs_to` with a nil key, read nothing and never raise. Assigning a `has_one` that was not loaded reads the old record first, so it raises too.

{% hint style="info" %}
Marking a struct record strict changes that copy only.
{% endhint %}

## Log Instead of Raising

In production a refused read can be logged instead:

```crystal
CQL.configure do |c|
  c.strict_loading_violation = :log  # warn on "cql.strict_loading", then read it
end
```

The default, `:raise`, suits development and specs.

## See Also

- [Avoid N+1 Queries](n-plus-one.md)
- [Optimize Queries](optimize-queries.md)
- [Configuration Reference](../../reference/configuration.md)
- [Error Codes](../../reference/error-codes.md)
