---
description: "Load associations and counts for a whole collection in a fixed number of queries, not one query per record."
---

# Avoid N+1 Queries

## Spot the Pattern

For call-site diagnostics, set `config.detection.capture_backtrace = true` on a performance configuration and keep
`config.monitoring.async = false`. Newly detected patterns expose `pattern.backtrace`; a growing count preserves
the first captured stack. Stack capture is off by default and the detector retains at most 100 patterns. In async
mode the stack belongs to the monitoring worker, so use synchronous monitoring when investigating an application
call site. This does not make full query building or row materialization allocation-free.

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
    integer :comments_total, default: 0
    bigint :user_id
  end
  table :comments do
    primary :id, Int64, auto_increment: true
    text :body
    bigint :post_id
    bigint :author_id, null: true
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
  property comments_total : Int32 = 0
  property user_id : Int64
  belongs_to :user, User, foreign_key: :user_id
  has_many :comments, Comment, foreign_key: :post_id

  def initialize(@title : String, @user_id : Int64)
  end
end

class Comment
  include CQL::ActiveRecord::Model(Int64)
  db_context AppDB, :comments
  property body : String
  property post_id : Int64
  property author_id : Int64?
  belongs_to :author, User, foreign_key: :author_id

  def initialize(@body : String, @post_id : Int64, @author_id : Int64? = nil)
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

require "spec"

module Factory
  def self.post : Post
    Post.create!(title: "Post", user_id: 1_i64)
  end
end

schema = AppDB
-->

```crystal
# ❌ 1 query for the posts, then 1 query per post on first access to post.user
posts = Post.all
posts.each { |post| puts post.user.try(&.name) }
# SELECT posts.id, posts.title, posts.user_id FROM posts
# SELECT users.id, users.name, ... FROM users WHERE users.id = ? LIMIT ?   <- once per post
```

With 100 posts this runs 101 queries. Calling `user.posts` for every user does the same in the other direction.

## Preload Associations

```crystal
# ✅ 2 queries: posts, then SELECT ... FROM users WHERE users.id IN (?, ?)
posts = Post.preload(:user).all
posts.each { |post| puts post.user.try(&.name) }

# ✅ One extra query per association
# SELECT ... FROM posts WHERE posts.user_id IN (?, ?)
# SELECT ... FROM profiles WHERE profiles.user_id IN (?, ?)
users = User.preload(:posts, :profile).all
users.each { |user| puts user.posts.size }  # no query
```

Name what to load below an association as a key, as `joins` does. Each level costs one query (two for a
`through:` or `many_to_many` association), whatever the number of records:

```crystal
# 4 queries: users, their posts, those posts' comments, those comments' authors
users = User.preload(posts: {comments: :author}).all
users.each { |user| user.posts.each { |post| post.comments.each(&.author) } }  # no query
```

{% hint style="info" %}
**`preload`** handles `has_many`, `belongs_to`, `has_one`, `many_to_many` and `through:`, splits the `IN` list at the database's bind limit, and shares one instance per `belongs_to` target. It skips associations declared with `cache: false` and refuses a name the model does not declare: a literal (`:postz`) does not compile, a String or a name below the first level raises `ArgumentError` before any query. Nothing loads below a polymorphic `belongs_to` or below struct records (`ArgumentError`); [Optimize Queries](optimize-queries.md) lists its other limits.
{% endhint %}

## Filter Through a Join

```crystal
# SELECT posts.id, ... FROM posts INNER JOIN users ON (users.id = posts.user_id) AND (users.active = ?)
posts = Post.query.joins(:user) { user.active == true }.all
```

The join filters rows but does not populate `post.user`. Use `left_joins` to keep posts without a match, and
[`eager_load`](eager-load.md) to filter and load the users in the same query.

## Load by Hand

For a relation CQL does not model, load the targets once and index them:

```crystal
posts = Post.all
users_by_id = User.where(id: posts.compact_map(&.user_id).uniq).all.index_by(&.id)

posts.each { |post| puts users_by_id[post.user_id]?.try(&.name) }  # 2 queries in total
```

## Count Per Parent

```crystal
# ❌ One COUNT per post: SELECT COUNT(*) FROM comments WHERE comments.post_id = ?
posts.each { |post| puts post.comments.count }

# ✅ SELECT comments.post_id, COUNT(comments.id) FROM comments GROUP BY comments.post_id
counts = AppDB.query
  .from(:comments)
  .select(:post_id, count: :id)
  .group(:post_id)
  .all(as: {Int64, Int64})
  .to_h

posts.each { |post| puts counts[post.id!]? || 0 }
```

For a count read on every page, keep it in a column; its default fills the existing rows (see
[Add a Column With a Default](../migrations/add-columns.md#add-a-column-with-a-default)):

```crystal
# Migration
schema.alter :posts do
  add_column :comments_total, Int32, default: 0, null: false
end

# In the Post model: property comments_total : Int32 = 0
def add_comment(post : Post, body : String)
  Comment.create!(post_id: post.id!, body: body)
  post.comments_total = post.comments.count.to_i32
  post.save!
end

Post.order(comments_total: :desc).limit(10).all  # no COUNT queries
```

{% hint style="warning" %}
`has_many :comments` already defines `comments_count`, which runs a COUNT query each call. A counter column named `comments_count` is shadowed by it, so give the column another name.
{% endhint %}

## Find and Verify

```crystal
CQL::Telemetry.log_queries  # debug lines on the "cql.telemetry" log source
# [select] 0.01ms SELECT users.id, ... FROM users WHERE users.id = ? LIMIT ? (2 params)   <- repeated per post

CQL::Performance.enable_development_mode!  # the N+1 detector
CQL::Performance.metrics.issues_by_type(:n_plus_one).each { |issue| puts issue.message }
# N+1 pattern detected: Query repeated 10 times
```

The detector, its window and its severities are in [Profile Queries and Detect N+1](../observability/query-profiler.md).

Once fixed, guard the query count in a spec (`Factory` is from [Set Up Test Databases and Factories](../testing/test-database.md#build-records-with-factories)):

{% code title="spec/n_plus_one_spec.cr" %}
```crystal
require "./spec_helper"

def count_queries(&) : Int32
  count = 0
  CQL::Telemetry.subscribe("query_count") { count += 1 }
  yield
  count
ensure
  CQL::Telemetry.unsubscribe("query_count")
end

describe "Post list" do
  it "loads posts and their authors in two queries" do
    3.times { Factory.post }
    count_queries { Post.preload(:user).all.each(&.user) }.should eq(2)
  end
end
```
{% endcode %}

Without `preload(:user)` the block runs 4 queries (the posts, then one per post) and the example fails.

## See Also

- [Optimize Queries](optimize-queries.md)
- [Refuse Lazy Loads With Strict Loading](strict-loading.md)
- [Profile Queries and Detect N+1](../observability/query-profiler.md)
- [Telemetry](../observability/telemetry.md)
- [Set Up Has Many](../relationships/has-many.md)
- [Load Associations in One Query With eager_load](eager-load.md)
