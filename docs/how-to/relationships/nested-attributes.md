---
description: "Build, change and delete a has_many association's records from rows of attributes with accepts_nested_attributes_for, written by the owner's save in one transaction."
---

# Save Nested Records

`accepts_nested_attributes_for :posts` gives the owner a `posts_attributes=` writer. Each row builds, changes or
deletes a post; the owner's next `save` writes all of it in one transaction, or none of it.

## Declare It

```crystal
require "cql"

AppDB = CQL::Schema.define(:app, adapter: CQL::Adapter::SQLite, uri: "sqlite3://./app.db") do
  table :users do
    primary :id, Int64, auto_increment: true
    text :name
  end

  table :posts do
    primary :id, Int64, auto_increment: true
    text :title, null: true
    bigint :user_id, null: true
  end
end

class Post
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: AppDB, table: :posts

  property title : String? = nil
  property user_id : Int64? = nil
  validate :title, presence: true

  def initialize(@title : String? = nil) # callable without arguments: rows are built with Post.from_hash
  end
end

class User
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: AppDB, table: :users

  property name : String = ""
  has_many :posts, Post, autosave: true # a has_many with autosave, declared first
  accepts_nested_attributes_for :posts,
    allow_destroy: true,                                         # honour :_destroy
    limit: 50,                                                   # more rows raise ArgumentError
    reject_if: ->(row : Hash(Symbol, DB::Any)) { row[:title]?.nil? } # skip new rows it answers true for

  def initialize(@name : String = "")
  end
end
```

## Assign Rows

```crystal
user = User.find!(1_i64)
user.posts_attributes = [
  {:title => "Hello"} of Symbol => DB::Any,                # no :id: a new post
  {:id => 4_i64, :title => "Renamed"} of Symbol => DB::Any, # changes post 4 (an id or its text)
  {:id => "5", :_destroy => "1"} of Symbol => DB::Any,      # deletes post 5 (true, 1, "1", "true")
]
user.posts.marked_for_destruction # => [post 5]
user.save!                        # DELETE, then INSERT and UPDATE, with the user, in one transaction

user.posts_attributes = [{:id => 99_i64} of Symbol => DB::Any] # not one of the user's posts
# => raises CQL::RecordNotFound; no row of the list is applied
```

Keys other than `:id` and `:_destroy` are assigned to the post, and are what `reject_if` receives. An id may appear
in one row only (`ArgumentError` otherwise). Without `allow_destroy: true`, `:_destroy` is ignored.
A marked post is deleted with `delete!`, so its callbacks and `dependent:` run, before the other posts are saved.

## When Something Fails

```crystal
user.posts_attributes = [{:title => ""} of Symbol => DB::Any] # an invalid new post (reject_if skips only nil)
user.save        # => false, nothing written
user.errors[:posts] # => ["posts is invalid: title must be present"]
```

A post whose delete is refused (`before_destroy` returning false, `dependent: :restrict_with_error`) also makes `save`
false, with `posts could not be deleted` on `errors[:posts]`; `save!` raises `CQL::RecordNotSaved`. The rows stay
assigned: call `save` again rather than assigning them again (a marked id is no longer among the posts). Only `has_many` takes nested attributes.

{% hint style="warning" %}
Every key of a row is assigned, whatever the column. Build rows from the fields a form may change, never from all
the request's parameters.
{% endhint %}

## See Also

- [Set Up Has Many](has-many.md)
- [Add Validations](../models/add-validations.md)
- [Use Callbacks](../models/use-callbacks.md)
- [Error Codes](../../reference/error-codes.md)
