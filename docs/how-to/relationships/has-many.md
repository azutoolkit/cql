---
description: "Declare has_many on the model whose related records hold the foreign key, such as a User with many posts."
---

# Set Up Has Many

## Declare the Association

```crystal
AppDB = CQL::Schema.define(:app_db, adapter: CQL::Adapter::SQLite, uri: "sqlite3://./app.db") do
  table :users do
    primary :id, Int64, auto_increment: true
    column :name, String
  end

  table :posts do
    primary :id, Int64, auto_increment: true
    references :user, null: true
    column :title, String
    column :published, Bool, default: false
  end
end

class User
  include CQL::ActiveRecord::Model(Int64)

  property name : String = ""

  def initialize(@name : String = "")
  end

  has_many :posts, Post, dependent: :destroy
end

class Post
  include CQL::ActiveRecord::Model(Int64)

  property user_id : Int64?
  property title : String = ""
  property published : Bool = false

  belongs_to :user, User

  def initialize(@title : String = "", @published : Bool = false)
  end
end
```

<!-- docs-check: skip reason="three alternative declarations of the same association; a model takes one (each checked by hand)" -->
```crystal
has_many :posts, Post                     # foreign key user_id: owner name + _id (Blog::User -> user_id)
has_many :posts, Post, :author_id         # or foreign_key: :author_id
has_many :posts, Post, dependent: :nullify # :destroy, :delete_all, :nullify or :restrict_with_error
```

These fail to compile: a non-literal name or `foreign_key`, another `dependent:` value, a foreign key whose type differs from the owner's key type (`Post#user_id : Int32?` against `Model(Int64)`), and a foreign key that is the target's own primary key.

## Read the Posts

```crystal
user = User.find!(1)
user.posts.all              # => Array(Post), loaded once and cached on the collection
user.reload_posts           # forgets the cache after posts were written elsewhere; user.reload! does too
user.posts.count            # => Int64: SELECT COUNT(*) unless already loaded
user.posts_count            # same
user.posts_any?             # => Bool
user.posts.find(title: "Hello")       # => Array(Post)
user.posts.find_by(title: "Hello")    # => Post?
user.posts.exists?(published: true)   # => Bool

# where, order, order_by, limit and offset return a relation (QueryBuilder(Post)) scoped to the user
user.posts.where(published: true).order_by(id: :desc).limit(5).all
user.posts.where { title.starts_with("H") }.pluck(:title, as: String)
user.posts.query.ids         # query: the scoped relation, for any other query method

# Soft-deleted posts and those outside Post's default_scope are hidden, here and in preload.
# To read them, start from the model:
Post.unscoped.where(user_id: user.id) # a soft-deletable Post also has with_deleted and only_deleted

User.preload(:posts).all    # one extra query per chunk of the bind limit
```

## Reuse the Owner on Loaded Posts

Every post `user.posts` loads (`all`, `each`, `find`, `find_by`), preloads, builds, creates or adds has its `user` set
to `user`, so reading it back runs no query and returns the same object:

```crystal
user.posts.all.each { |post| post.user }   # no query per post
user.posts.build(title: "Draft").user      # => user
```

CQL finds that `belongs_to` when the program compiles: the one on `Post` whose foreign key is the association's
and that leads back to `User`. When none or several fit (a post with both `author_id` and `editor_id` pointing at
users), nothing is set; name it, or turn it off:

<!-- docs-check: setup
class Post
  property editor_id : Int64?
  belongs_to :editor, User
end
-->

<!-- docs-check: in="class User" -->
```crystal
has_many :reviewed, Post, foreign_key: :editor_id, inverse_of: :editor  # sets post.editor
has_many :drafts, Post, inverse_of: false                               # sets nothing
```

A name that is not a `belongs_to` of `Post`, one that leads to another model or uses another key, or one declared
with `cache: false` fails to compile. Posts read through a relation (`user.posts.where(...)`, `order_by`, `limit`,
`query`) do not get the owner, and neither do posts of a struct owner: a struct is copied, and the copy would go stale
(naming `inverse_of:` on a struct fails to compile).

## Add Posts

<!-- docs-check: setup
post = Post.find!(1)
-->

```crystal
user = User.create!(name: "Ada")   # the parent must be saved, or UnsavedRecord is raised

user.posts.create(title: "First")  # Post.new(title: "First"), user_id set, validated INSERT
user.posts.build(title: "Draft")   # same, not saved
user.posts << Post.new("Second")   # sets user_id and INSERTs without validation
user.posts << post                 # a saved post: sets user_id and UPDATEs it, with validations and callbacks
user.create_posts([Post.new("Third")])  # several records are saved all or none

# One multi-row INSERT per chunk; no validations or callbacks; returns the row count
user.insert_posts_all([{title: "Fourth"}, {title: "Fifth"}])  # => 2
```

`insert_posts_all` sets `user_id` on every row, replacing any value a row gives, and takes hashes or named tuples and `batch_size:` as `insert_all` does; the foreign key counts toward the bind-parameter limit.

## Save Posts With a New User

With `autosave: true`, `build` works on a new user, and `save` saves the posts built after the user, pointed at its
new id, in the same transaction, with the loaded posts that changed:

<!-- docs-check: setup
require "cql"
AppDB = CQL::Schema.define(:app_db, adapter: CQL::Adapter::SQLite, uri: "sqlite3://./app.db") do
  table :users do
    primary :id, Int64, auto_increment: true
    column :name, String
  end
  table :posts do
    primary :id, Int64, auto_increment: true
    column :user_id, Int64, null: true
    column :title, String
  end
end
class Post
  include CQL::ActiveRecord::Model(Int64)
  property user_id : Int64?
  property title : String = ""
  def initialize(@title : String = "")
  end
end
class User
  property name : String = ""
  def initialize(@name : String = "")
  end
end
post = Post.find!(1)
-->

```crystal
class User
  include CQL::ActiveRecord::Model(Int64)
  has_many :posts, Post, autosave: true
end

user = User.new("Ada")
user.posts.build(title: "Draft")   # held in user.posts.built; user may be new
user.posts.to_a                    # => [] without a query: a new user has no posts
user.save!                         # INSERT the user, then the post with its user_id

user.posts.first.title = "Edited"
user.save!                         # also saves the loaded post that changed
```

`each`, `size`, `count`, `empty?`, `find`, `find_by` and `posts_count` answer as for no posts; `create`, `<<`,
`where` and the other query methods still need a saved user (`UnsavedRecord`). A post built waits in
`user.posts.built`, not in `each` or `size`, until the user's save commits; `reload_posts`, `clear_posts_cache` and
`reload!` drop it. A struct `Post` is held as a copy: give `build` every attribute, and neither change nor save what
it returns.

A post that is not saved rolls the user's write back: `save` returns false with `user.errors[:posts]` (`posts is
invalid: title must be present`), `save!` raises `CQL::RecordNotSaved`, and the posts stay built for the next save
(on a bare `DB::Connection` outside a transaction `save` raises `DB::Rollback` and the user stays written). Changed
posts are found with [DirtyTracking](../models/dirty-tracking.md); without it every loaded post is saved with the
user. Only `save` and `save!` autosave, and two class records that autosave each other are saved once each.

## Remove Posts

```crystal
user.posts.delete(post)      # => Bool: DELETE of that post if it is the user's, without callbacks
user.posts.delete_all        # => Int64: one DELETE ... WHERE posts.user_id = ?, without callbacks
user.posts.nullify_all       # => Int64: one UPDATE ... SET user_id = NULL
user.posts.clear             # follows dependent: (nullifies when undeclared or :restrict_with_error)
user.posts.ids = [3_i64, 4_i64] # points those posts at the user
```

When `Post` is [soft-deletable](../models/soft-delete.md), `delete` and `delete_all` set `deleted_at` and run its destroy callbacks instead of removing the rows. Ids are in the target's key type, which need not be the owner's: `user.posts.ids` is an `Array(Int64)` for a `Model(Int64)` post even when the user is a `Model(Int32)`.

With `dependent: :destroy`, `clear` calls each post's `delete!` in one transaction: when one raises (a stale [locked](../models/optimistic-locking.md) post), it rolls back and every post stays, those deleted before it included.

## When the Parent Is Deleted

`dependent:` chooses what `user.delete!` does with the user's posts. It reads them from the database, so it covers posts never loaded or added since `user.posts` was loaded, and posts the association hides (outside `Post`'s `default_scope`, or soft deleted). `clear` covers those too:

| `dependent:` | Effect on the posts |
|---|---|
| `:destroy` | Calls each post's `delete!`, so its callbacks and own `dependent:` associations run. A halting `before_destroy` raises `RelationError` and nothing is deleted. |
| `:delete_all` | One `DELETE ... WHERE user_id = ?`, without callbacks |
| `:nullify` | One `UPDATE ... SET user_id = NULL`; the column must be nullable |
| `:restrict_with_error` | Raises `CQL::ActiveRecord::Relations::BaseRelation::RelationError` while the user has posts |
| not declared | Nothing; the database's foreign key decides |

- **Order.** `:restrict_with_error` is checked first, before `before_destroy` and before anything is deleted. The other strategies run after the callbacks, in declaration order, and the user's row goes last.
- **Transaction.** The strategies and the user's `DELETE` run in one transaction, or a savepoint inside an open one, so an error leaves the posts and the user unchanged.
- **Soft deletes.** A [soft-deletable](../models/soft-delete.md) user applies them on `delete!` and `force_delete!`.
- **Bulk deletes.** `User.where(...).delete_all` deletes record by record, in one transaction, when the model declares any `dependent:`. The class-level `User.delete!(id)`, `delete_by!` and `delete_all` skip the strategies, except that a soft-deletable model's `delete!(id)` and `delete_by!` go through each record's `delete!`.

To cover the class-level deletes too, let the database cascade, and leave `dependent:` undeclared if it should do the work alone:

<!-- docs-check: in="AppDB.table :posts do" -->
```crystal
references :user, null: true, on_delete: :cascade
```

## See Also

- [Set Up Belongs To](belongs-to.md)
- [Set Up Has One](has-one.md)
- [Set Up Many-to-Many](many-to-many.md)
- [Delete Records](../data-operations/delete.md)
- [Avoid N+1 Queries](../performance/n-plus-one.md)
- [Implement Soft Deletes](../models/soft-delete.md)
