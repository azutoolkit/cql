---
description: "Reach the records an association of an association leads to with has_many through: and has_one through:."
---

# Set Up Through Associations

`through:` reads, and over a join model links, the records at the end of two associations: a post's tags through its taggings, an author's comments through their posts, a comment's author through its post.

## Declare the Models

```crystal
require "cql"

AppDB = CQL::Schema.define(:app, adapter: CQL::Adapter::SQLite, uri: "sqlite3://./app.db") do
  table :authors do
    primary :id, Int64, auto_increment: true
    text :name
  end

  table :posts do
    primary :id, Int64, auto_increment: true
    text :title
    bigint :author_id
  end

  table :comments do
    primary :id, Int64, auto_increment: true
    text :body
    bigint :post_id
  end

  table :tags do
    primary :id, Int64, auto_increment: true
    text :name
  end

  table :taggings do
    primary :id, Int64, auto_increment: true
    bigint :post_id
    bigint :tag_id
  end
end

class Author
  include CQL::ActiveRecord::Model(Int64)
  db_context AppDB, :authors

  property name : String = ""
  has_many :posts, Post
  has_many :comments, Comment, through: :posts
end

class Post
  include CQL::ActiveRecord::Model(Int64)
  db_context AppDB, :posts

  property title : String = ""
  property author_id : Int64 = 0_i64
  belongs_to :author, Author
  has_many :comments, Comment
  has_many :taggings, Tagging
  has_many :tags, Tag, through: :taggings
  has_many :labels, Tag, through: :taggings, source: :tag
end

class Comment
  include CQL::ActiveRecord::Model(Int64)
  db_context AppDB, :comments

  property body : String = ""
  property post_id : Int64 = 0_i64
  belongs_to :post, Post
  has_one :author, Author, through: :post
end

class Tag
  include CQL::ActiveRecord::Model(Int64)
  db_context AppDB, :tags

  property name : String = ""
end

class Tagging
  include CQL::ActiveRecord::Model(Int64)
  db_context AppDB, :taggings

  property post_id : Int64 = 0_i64
  property tag_id : Int64 = 0_i64
  belongs_to :post, Post
  belongs_to :tag, Tag
end
```

`through:` names a `has_many`, `has_one` or `belongs_to` association of the model. The association at the other end, the source, is found on that model by the singular of the name (`tags` finds `tag`), then by the name itself; `source:` names it when neither fits. The singular only drops a final `s` or turns `ies` into `y`. A wrong name or source is a compile error.

## Read Them

```crystal
post = Post.find!(1_i64)
post.tags.map(&.name)                  # SELECT ... FROM tags WHERE tags.id IN (SELECT tag_id FROM taggings WHERE post_id = ?)
post.tags.where(name: "crystal").count # a relation: chain, count, iterate
Author.find!(1_i64).comments.to_a      # comments of every post of the author
Comment.find!(1_i64).author            # => Author?
```

`has_many ..., through:` returns a relation of the target model, read on the first iteration and kept; `reload_tags` or `reload!` starts over. Each target appears once, however many paths lead to it. `has_one ..., through:` returns the record or nil, read once and kept (`author_loaded?`). An unsaved owner has none and runs no query. The kept records do not follow a later change of the owner's key (a through a `belongs_to`, after `comment.post_id = other`): call `reload_<name>` then.

The through model's default scope applies to the subquery, so a soft-deleted tagging no longer links its tag; the target's default scope applies to the result.

## Preload and Join Them

```crystal
Post.query.preload(:tags).to_a              # 3 statements: posts, taggings, tags
Post.joins(:tags).where { tags.name == "crystal" }.to_a
```

Preloading reads the through rows in one statement and the targets in another (per chunk of ids). `joins(:tags)` joins both steps, as `joins(taggings: :tag)` would: a join does not apply the through model's default scope, so add its condition yourself. A join block (`joins(:tags) { ... }`) and `where.missing(:tags)` do not follow a through association and raise `ArgumentError`; name both steps instead (`joins(taggings: :tag)`).

## Link and Unlink Them

Over a join model (`through:` a `has_many` whose source is a `belongs_to`) the owner gets writers:

```crystal
post = Post.find!(1_i64)
tag = Tag.find!(2_i64)
post.add_tags(tag)                          # save! a tagging, unless one links them already
post.add_tags([tag, Tag.find!(3_i64)])      # several, in one transaction
post.remove_tags(tag)                       # => Bool: delete its taggings; the tag stays
post.clear_tags                             # => Int64: delete every tagging of the post
```

`add_tags` saves a new tag first and returns the saved records (use them with a struct `Tag`). Taggings are saved with `save!` (validations, callbacks, counter caches); one outside the join model's default scope is no link. Removing ignores that scope, as `delete_all` does. The owner must be saved; other through shapes have no writers.

{% hint style="info" %}
Without a unique index on `(post_id, tag_id)`, two concurrent `add_tags` can link a pair twice.
{% endhint %}

{% hint style="info" %}
A through association of a through association is not supported.
{% endhint %}

## See Also

- [Set Up Has Many](has-many.md)
- [Set Up Has One](has-one.md)
- [Set Up Belongs To](belongs-to.md)
- [Set Up Many-to-Many](many-to-many.md)
- [Avoid N+1 Queries](../performance/n-plus-one.md)
