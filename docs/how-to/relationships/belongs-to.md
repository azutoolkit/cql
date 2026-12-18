---
description: "Declare belongs_to on the model that holds the foreign key, such as a Comment with a post_id."
---

# Set Up Belongs To

## Declare the Association

```crystal
AppDB = CQL::Schema.define(:app_db, adapter: CQL::Adapter::SQLite, uri: "sqlite3://./app.db") do
  table :posts do
    primary :id, Int64, auto_increment: true
    column :title, String
  end

  table :comments do
    primary :id, Int64, auto_increment: true
    column :body, String
    column :post_id, Int64, null: true
    foreign_key [:post_id], references: :posts, references_columns: [:id]
  end
end

class Post
  include CQL::ActiveRecord::Model(Int64)

  property title : String = ""

  def initialize(@title : String = "")
  end
end

class Comment
  include CQL::ActiveRecord::Model(Int64)

  property body : String = ""
  property post_id : Int64?          # nilable even when the column is NOT NULL

  belongs_to :post, Post             # the key is :post_id, from the association's name

  def initialize(@body : String = "", @post_id : Int64? = nil)
  end
end
```

Declare the foreign key nilable: `post=`, `create_post`, `delete_post` and `clear_post` assign `nil` to it, and they do not compile against an `Int64` property.

| Option | Default | Effect |
|---|---|---|
| third argument, or `foreign_key:` | `:<name>_id` (`:post_id` for `belongs_to :post`) | The property that holds the parent's id. Name it when it differs: `belongs_to :author, User, :user_id`. The model must declare that property before the association; a missing one is a compile error that names it. |
| `optional:` | `true` | `comment.post` returns `Post?`. With `false` it returns `Post` and raises `InvalidAssociation` when the foreign key is `nil` or `0`, or `DB::NoResultsError` when the post is missing. |
| `cache:` | `true` | The post is cached on the comment after the first read. With `false` it is read on every call, and `preload(:post)` silently skips it. |

## Read the Parent

```crystal
comment = Comment.find!(1)
comment.post.try(&.title)   # => "Hello" (Post?, read once, then cached)
comment.post_loaded?        # => true
comment.reload_post         # reads it again

# 2 queries for any number of comments: the comments, then
# SELECT ... FROM posts WHERE posts.id IN (?, ...) per chunk of the bind limit
Comment.preload(:post).all.each { |c| c.post.try(&.title) }
```

## Set and Change the Parent

```crystal
post = Post.create!(title: "Hello")

Comment.create!(body: "First", post_id: post.id!)   # set the foreign key directly

comment = Comment.new("Second")
comment.post = post         # sets post_id; the post must be saved (soft-deleted counts), or UnsavedRecord is raised
comment.save!

comment = Comment.new("Third")
comment.build_post(title: "Draft")     # Post.new(title: "Draft"): not saved, post_id unset
comment.create_post(title: "New")      # validates and INSERTs the post, sets post_id
comment.save!                          # the comment itself is not saved by create_post

comment.update_post(title: "Edited")   # assigns and save!s the post; AssociationNotFound if none
comment.delete_post                    # => Bool, DELETE without callbacks; clears post_id
comment.clear_post                     # post_id = nil (InvalidAssociation with optional: false)
```

`build_post` and `create_post` call `Post.new` with the arguments you pass, so `Post` needs a matching `initialize`.

## Save a New Parent With the Record

`autosave: true` lets the writer take a post that is not saved yet; `save` then saves the post first, in the
comment's transaction, and writes its new id as `post_id`:

<!-- docs-check: setup
require "cql"
AppDB = CQL::Schema.define(:app_db, adapter: CQL::Adapter::SQLite, uri: "sqlite3://./app.db") do
  table :posts do
    primary :id, Int64, auto_increment: true
    column :title, String
  end
  table :comments do
    primary :id, Int64, auto_increment: true
    column :body, String
    column :post_id, Int64, null: true
  end
end
class Post
  include CQL::ActiveRecord::Model(Int64)
  property title : String = ""
  def initialize(@title : String = "")
  end
end
class Comment
  property body : String = ""
  def initialize(@body : String = "", @post_id : Int64? = nil)
  end
end
-->

```crystal
class Comment
  include CQL::ActiveRecord::Model(Int64)

  property post_id : Int64?
  belongs_to :post, Post, autosave: true
end

comment = Comment.new("First")
comment.post = Post.new("Hello")   # no UnsavedRecord with autosave
comment.save!                      # INSERT the post, then the comment with its id
```

The post the comment holds (assigned, or read once, while `post_id` still names it) is saved with `save`, its own
callbacks and validations included, when it is new or has unsaved changes; a post model without `DirtyTracking`
cannot say, so a post it holds is saved with every save of the comment. A `post_id` set by hand after the post was
assigned wins: that post is then neither saved nor written. A post that is not saved stops the save: `save` returns
false with `comment.errors[:post]` (`post is invalid: title must be present`), `save!` raises `CQL::RecordNotSaved`,
and the save's transaction is rolled back, with any other parent saved before it. When the comment's own write
fails, the post's insert is rolled back too. Both hold when the comment and the post use the same schema (the
comment's binding is given to a new post). A rolled-back save puts the post the comment held and `post_id` back
as they were; for a struct comment only when its own save fails, not when an outer transaction rolls back.

Only `save` and `save!` autosave: `comment.create!` and `update!` run no callbacks, so they write `post_id` as it
is, which is nil for a post not saved yet. The comment's validations run before the post is saved, so a rule that
requires `post_id` fails for a new post. With a `has_one ... autosave: true` on the other side, two class records
are saved once each. A record on a bare `DB::Connection` outside a transaction has no transaction to roll back: a
post that is not saved raises `DB::Rollback` from `save` there. `build_post` does not hold the post it builds: assign
it. A polymorphic `belongs_to` does not autosave.

## Keep a Count in the Parent

`counter_cache:` keeps the number of comments in a column of the post, so showing it runs no `COUNT`:

<!-- docs-check: setup
require "cql"
AppDB = CQL::Schema.define(:app_db, adapter: CQL::Adapter::SQLite, uri: "sqlite3://./app.db") do
  table :posts do
    primary :id, Int64, auto_increment: true
    column :title, String
    integer :comments_count, default: 0
  end
  table :comments do
    primary :id, Int64, auto_increment: true
    column :post_id, Int64, null: true
  end
end
post = Post.find!(1)
-->

```crystal
class Post
  include CQL::ActiveRecord::Model(Int64)

  property title : String = ""
  property comments_count : Int32 = 0 # a column of posts, default 0
  has_many :comments, Comment
end

class Comment
  include CQL::ActiveRecord::Model(Int64)

  property post_id : Int64?
  belongs_to :post, Post, counter_cache: true # or counter_cache: :replies_count
end

post.comments_count # reads the column; no query
```

`true` names the column after the model's own name, plural (`Comment` counts in `comments_count`, `BlogComment` in
`blog_comments_count`); a Symbol names it. Each change is one `UPDATE posts SET comments_count =
COALESCE(comments_count, 0) + ? WHERE id = ?` (no scopes, so a soft-deleted post is counted too), in the transaction
of the write, and it raises the post's lock version if it has one.

| Counted | How |
|---|---|
| Inserting a comment: `save`, `create!`, `post.comments.create`, `<<`, `create_comments` | adds one |
| Updating one that changes `post_id`: `save`, `update!`, `Comment.update!(id, ...)` | moves one from the old post to the new |
| Destroying one with callbacks: `delete!`, `force_delete!`, `post.comments.delete`, a relation's `delete_all` | subtracts one |
| A soft-deletable comment's soft delete and `restore!` | subtracts one, adds it back |

An update that writes `post_id` reads its stored value first (locked where the database can), one extra query: with
`DirtyTracking` only an update that changes it, without it every `save` and `update!` of a comment, since those write
all columns. Moving the key of a soft-deleted comment moves no count.

Writes that change rows without loading records are not counted: `update_all`, `update_columns`, `insert_all`
(and `insert_comments_all`), `upsert_all`, `Comment.delete!(id)`, `Comment.delete_by!`, `Comment.delete_all`, a
collection's `nullify_all` and `ids=`, and `restore_all`. A soft-deletable comment deleted by one of them and later
`restore!`d is added back without having been subtracted. Count again with
`Post.reset_counters(post.id!, :comments_count)`.

`save` and `update!` of a post never write the column (`Post.update!(id, ...)` with the column named does), so a post loaded before a comment was added cannot put back its old
count, and a value you assign to it is not saved: change it with `update_counters` or `reset_counters`, and
`reload!` a loaded post to see the new value. `post.comments_count` reads the column when the property is declared
before `has_many :comments` (as above); declared after it, the property replaces the counting method anyway.

The post must declare the column as a non-nil `Int32` or `Int64`, or the program does not compile. A polymorphic
`belongs_to` keeps no counter cache.

## Touch the Parent

`touch:` sets a time column of the post whenever one of its comments is written, so the post's `updated_at` (a cache
key, a "last activity" column) follows its comments:

<!-- docs-check: new-program -->
```crystal
class Comment
  include CQL::ActiveRecord::Model(Int64)

  property post_id : Int64?
  belongs_to :post, Post, touch: true # or touch: :last_comment_at
end
```

`true` sets `updated_at`; a Symbol names another column. The post must declare it as a `Time` (`Time?` too), or the
program does not compile. Each touch is one `UPDATE posts SET updated_at = ? WHERE id IN (?)`, in the transaction of the
write, with no callbacks, no scopes and no change to the post's lock version; it does not touch the post's own parents.

| Touched | Posts touched |
|---|---|
| Inserting a comment: `save`, `create!`, `post.comments.create`, `<<` | its post |
| Updating one: `save`, `update!`, `Comment.update!(id, ...)` | its post, and the old one when `post_id` changes |
| Destroying one with callbacks, a soft delete and `restore!` | its post |

An update reads the comment's stored `post_id` first (locked where the database can), one extra query. With
`DirtyTracking` a `save` that changes nothing writes nothing and touches nothing; without it every `save` touches.
The writes that a counter cache does not count (`update_all`, `insert_all`, `Comment.delete_all`, ...) touch nothing
either. A post already loaded keeps its old value until `reload!`; saved without `DirtyTracking` it writes every column,
so a column other than `updated_at` (which `save` stamps again) gets its old value back. Every touch also holds the
post's row lock until the write commits, and a post destroyed with `dependent: :destroy` is touched once per comment. A polymorphic `belongs_to` touches no
parent. `counter_cache:` and `touch:` can be used together.

## Rely on Compile-Time Checks

<!-- docs-check: compile-fail-block -->
```crystal
class Reply
  include CQL::ActiveRecord::Model(Int64)

  property post_id : Int32?

  # Error: CQL belongs_to error in Reply: foreign key `:post_id` type Int32 does not match
  # Post.id! primary key type Int64. Change `:post_id` to Int64 or update the target model primary key type.
  belongs_to :post, Post, :post_id
end
```

The association name and foreign key must be Symbol literals, and the foreign key needs a getter. A target declared later is checked once all files are loaded.

## See Also

- [Set Up Has Many](has-many.md)
- [Set Up Has One](has-one.md)
- [Avoid N+1 Queries](../performance/n-plus-one.md)
- [Define a Model](../models/define-model.md)
- [Add Validations](../models/add-validations.md)
