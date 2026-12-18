---
description: "Name reusable query fragments on a model with scope, then chain them like any query method."
---

# Create Query Scopes

## Define Scopes

```crystal
class Post
  include CQL::ActiveRecord::Model(Int64)
  db_context AppDB, :posts

  property title : String = ""
  property user_id : Int64?
  property published : Bool = false
  property views_count : Int64 = 0
  property deleted_at : Time?
  property created_at : Time?

  scope :published, -> { where(published: true) }
  scope :draft, -> { where(published: false) }
  scope :popular, ->(min_views : Int32) { where { views_count >= min_views } }
  scope :recent, ->(days : Int32) { where { created_at > days.days.ago } }
  scope :by_author, ->(user_id : Int64) { where(user_id: user_id) }
  scope :newest_first, -> { order_by(created_at: :desc) }
  scope :featured, -> { where(published: true).where { views_count > 1000 }.order_by(views_count: :desc) }
  scope :active, -> { where { deleted_at == nil }.where(published: true) } # a "default" to start from
end
```

`scope` defines a class method (`Post.published`) and a `QueryBuilder` method, so scopes chain with each other and with `where`, `order_by` and `limit`. The body runs on the query it is chained to, as if written there: call the builder's methods (`where`, `order_by`, ...) in it. A body that starts its own query (`Post.query...`) replaces the chain, and a bare `query` is the chain's `CQL::Query`, which `query.where` changes in place. Lambdas have no default values: pass every argument, with the exact type (integer literals are `Int32`).

## Use Scopes

<!-- docs-check: setup
user = User.find!(1)
params = {} of String => String
-->

```crystal
Post.published.count                      # SELECT COUNT(*) FROM posts WHERE posts.published = ?
Post.popular(100).count                   # ... WHERE posts.views_count >= ?

Post.published.popular(100).recent(7).all # chain in any order; conditions are ANDed
Post.recent(7).published.popular(100).all
Post.published.newest_first.limit(10).all
Post.featured.limit(5).all                # ... ORDER BY posts.views_count DESC LIMIT ?
Post.active.order_by(created_at: :desc).all  # ... WHERE (posts.deleted_at IS NULL) AND (posts.published = ?)

# Scopes also follow where, order and limit, on the model or on an association:
Post.where(user_id: user.id!).published.all # ... WHERE (posts.user_id = ?) AND (posts.published = ?)
user.posts.query.published.count            # the same rows, from the association
Post.by_author(user.id!).draft.count
```

A scope body that starts again from the model (`Post.query.where(...)`) replaces the query it is chained on, so on an association it drops the parent filter: write scope bodies as `where(...)`, which continues the chain.

## Choose a Scope at Runtime

```crystal
class Post
  def self.published_if(condition : Bool)
    condition ? published : query # query is the unfiltered QueryBuilder
  end
end

Post.published_if(params["published"]? == "true").order_by(created_at: :desc).all
```

A plain class method like this starts a chain but cannot follow other query methods; use `scope` for that.

## Apply a Scope to Every Query

`default_scope` adds its conditions, order or anything else to every query of the model, `find` included. The block
runs on the relation each time a query starts, so it may read the current time; several apply in the order declared:

<!-- docs-check: setup
class Post
  property user_id : Int64?
end
-->

<!-- docs-check: new-program -->
```crystal
class Post
  include CQL::ActiveRecord::Model(Int64)
  db_context AppDB, :posts

  property title : String = ""
  property published : Bool = false

  default_scope { where(published: true) }
  default_scope { order_by(id: :desc) }
end

Post.where(title: "Hello") # ... WHERE (posts.published = ?) AND (posts.title = ?) ORDER BY posts.id DESC
Post.find(7)               # nil when post 7 is not published
Post.unscoped.count        # every row: no default scope, no soft-delete filter
Post.rewhere(published: false).count   # the scope's condition on published replaced, the rest kept
```

Where it applies:

| Applies | Does not apply |
| :--- | :--- |
| Every query from the model class: `where`, `find`, `find_by`, `count`, `exists?`, `pluck`, `update_all(**)`, `delete_all` on a relation | `Post.unscoped`, which also drops the soft-delete filter |
| `has_one` and `belongs_to` readers, `preload`, many-to-many lookups | A `has_many` collection read lazily (`user.posts`), as with soft deletes: add the condition after it |
| `with_deleted` and `only_deleted` on a soft-deletable model | Reading back a created row, `reload!`, `uniqueness:` checks and `dependent:` deletes, which see every row |
| | On a model that is not soft-deletable, the class methods `Post.delete!(id)`, `Post.update_all(hash)` and `Post.delete_all`, which write whatever rows the key or table names |

`default_scope` does not set attributes on new records: `Post.create!` writes what you pass, and returns the record
even when the default scope would hide it. Declare it on the model class itself; a subclass of a model cannot.

## List a Model's Scopes

```crystal
Post.defined_scopes.keys  # => ["published", "draft", "popular", "recent", ...]
CQL::ActiveRecord::Scopes::ScopeUtilities.scope_defined?(Post, "published") # => true
```

Each model's queries run that model's own scopes, so two models can define scopes with the same name.

## See Also

- [Filter with Where Clauses](filter-records.md)
- [Write Typed Queries](typed-where-dsl.md)
- [Build Complex Queries](complex-queries.md)
- [Paginate Results](pagination.md)
