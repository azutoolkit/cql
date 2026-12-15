---
description: "Let a record belong to one of several models with belongs_to polymorphic: and read the other side with has_many as: and has_one as:."
---

# Set Up Polymorphic Associations

A polymorphic association lets one table point at rows of several: a comment on a post or on a photo, an image owned by any model. Two columns name the row, its id and its model, and the model lists every model it can belong to, so the reader's type is known when the program compiles.

## Declare the Models

```crystal
require "cql"

AppDB = CQL::Schema.define(:app, adapter: CQL::Adapter::SQLite, uri: "sqlite3://./app.db") do
  table :posts do
    primary :id, Int64, auto_increment: true
    text :title
  end

  table :photos do
    primary :id, Int64, auto_increment: true
    text :url
  end

  table :comments do
    primary :id, Int64, auto_increment: true
    text :body
    references :commentable, polymorphic: true, null: true # commentable_id, commentable_type
  end
end

class Post
  include CQL::ActiveRecord::Model(Int64)
  db_context AppDB, :posts

  property title : String = ""
  has_many :comments, Comment, as: :commentable
end

class Photo
  include CQL::ActiveRecord::Model(Int64)
  db_context AppDB, :photos

  property url : String = ""
  has_many :comments, Comment, as: :commentable, dependent: :destroy
end

class Comment
  include CQL::ActiveRecord::Model(Int64)
  db_context AppDB, :comments

  property body : String = ""
  property commentable_id : Int64?
  property commentable_type : String?
  belongs_to :commentable, polymorphic: [Post, Photo]

  def initialize(@body = "")
  end
end
```

`belongs_to :commentable, polymorphic: [Post, Photo]` reads `commentable_id` and `commentable_type`; `foreign_key:` and `foreign_type:` name other columns. Every listed model needs the key type of the id column. `has_many ..., as: :commentable` (or `has_one ..., as:`) is the other side: it reads the target's polymorphic `belongs_to` of that name, which must list the owner. A missing column, an unlisted owner or a mismatched key type is a compile error.

## Read and Write Them

```crystal
post = Post.find!(1_i64)
comment = Comment.new("Nice")
comment.commentable = post # commentable_id = post.id, commentable_type = "Post"
comment.save!

comment.commentable # => Post | Photo | Nil
case target = comment.commentable
when Post  then target.title
when Photo then target.url
end

post.comments.create(body: "Hello") # sets both columns
post.comments.count
```

The type column holds the model's `polymorphic_name`, its class name (`Blog::Post` in a module). A record of a subclass of a listed model stores the listed model's name. Define `def self.polymorphic_name : String` in a model, after its `include CQL::ActiveRecord::Model`, to store another name. Rows already written keep the old name, which then names no listed model: update them in a migration first. A type that names none of the listed models raises `InvalidAssociation` when it is read or preloaded (a preload stops at the first such row).

The reader keeps the record it read while both columns stay the same; `reload_commentable` or `reload!` reads it again. Setting it to `nil` clears both columns, and the record must be saved before it is assigned. Unlike a plain `belongs_to`, a polymorphic one has no `build_`, `create_`, `update_`, `delete_` or `clear_` methods: the model to build is not known. On the other side, `has_many` filters on both columns, and writing (`create`, `<<`, `nullify_all`, `dependent:`) sets or clears both. A comment `post.comments` loads, preloads or builds has its `commentable` set to `post`, so reading it back runs no query ([inverse associations](has-many.md#reuse-the-owner-on-loaded-posts)).

## Preload and Join Them

```crystal
Comment.query.preload(:commentable).to_a # comments, then one statement per model they name
Post.query.preload(:comments).to_a
Post.joins(:comments).where { comments.body == "Nice" }.to_a # joins on the id and the type
```

A polymorphic `belongs_to` cannot be joined: its rows are in several tables. `Comment.joins(:commentable)` and `where.missing(:commentable)` raise `ArgumentError`. Query each model by its two columns instead.

{% hint style="info" %}
A through association cannot go through a polymorphic association, either side (`belongs_to ..., polymorphic:` or `has_many ..., as:`), or use one as its source.
{% endhint %}

## See Also

- [Set Up Belongs To](belongs-to.md)
- [Set Up Has Many](has-many.md)
- [Set Up Through Associations](through.md)
- [Avoid N+1 Queries](../performance/n-plus-one.md)
