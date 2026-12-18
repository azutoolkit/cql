---
description: "Look up model records by primary key or by attributes, and read single values without loading records."
---

# Find Records

## Find by Primary Key

<!-- docs-check: setup
class User
  property role : String = "member"
  property rank : Int32?
  property deleted_at : Time?

  def initialize
    @name = ""
    @email = ""
  end

  def admin? : Bool
    role == "admin"
  end
end

class Post
  property published : Bool = false
end
-->

```crystal
User.find(1)    # => User? (nil when no row matches); find? is the same method
User.find!(1)   # => User; raises DB::NoResultsError "No records found with id=1"
# SELECT users.id, users.name, ... FROM users WHERE users.id = ? LIMIT ?

User.find(1).try(&.name) || "Unknown"

User.find([3, 1])         # => Array(User), in the order given; a key with no row is skipped
User.find(3, 1)           # the same; keys are read in chunks the database's parameter limit allows
User.find!([3, 1, 99])    # raises DB::NoResultsError "No records found with id in 99"
User.find(["3", "1"])     # integer text is read as a key; a key the key type cannot hold is skipped
User.limit(1).find([3, 1]) # a limit or offset applies to all the keys at once; find! counts a key outside it as missing
# SELECT ... FROM users WHERE users.id IN (?, ?, ?)
```

{% hint style="info" %}
**`find`** renders its statement once per model and rebinds only the id. A model, or a subclass, that overrides `self.query` (for example with a per-request tenant filter) is rendered on every call, so the override always applies.
{% endhint %}

## Find by Attributes

```crystal
User.find_by(email: "ada@example.com")   # => User?
# SELECT users.id, ... FROM users WHERE users.email = ? LIMIT ?
User.find_by!(email: "ada@example.com")  # raises DB::NoResultsError when nothing matches

Post.find_by(user_id: 1_i64, published: true)
# ... WHERE (posts.user_id = ?) AND (posts.published = ?) LIMIT ?

User.find_by(deleted_at: nil)            # ... WHERE users.deleted_at IS NULL LIMIT ?
User.exists?(email: "ada@example.com")   # => true; SELECT users.id FROM users WHERE users.email = ? LIMIT ?
```

## First, Last and All

```crystal
User.first                            # => User?; ... FROM users LIMIT ? (no ORDER BY)
User.first?                           # same as first
User.first!                           # raises DB::NoResultsError when no row matches
User.order_by(id: :asc).first(3)      # => Array(User); ... LIMIT ? (or the relation's own limit, if smaller)
User.last                             # => User?; ... ORDER BY users.id DESC LIMIT ?
User.last!                            # raises DB::NoResultsError when no row matches
User.order_by(rank: :asc).last(3)     # => Array(User), in rank order; ... ORDER BY users.rank DESC, users.id DESC LIMIT ?
User.take; User.take(3); User.take!   # first, first(3), first!: LIMIT, no order added
User.where(email: "ada@example.com").sole   # the one row; DB::NoResultsError for none,
                                            # CQL::SoleRecordExceeded for more (reads at most two)
User.find_sole_by(email: "ada@example.com") # where(...).sole
# take, take! and sole query the database even when the relation is loaded

User.order_by(created_at: :desc).first   # newest
User.order_by(created_at: :asc).last     # newest too: the order reversed, ties to the higher id
# ... ORDER BY users.created_at DESC, users.id DESC LIMIT ?

User.all                              # => Array(User), a query each time
User.where(active: true).to_a         # => Array(User), read once and kept on the relation
```

## Iterate Over Records

```crystal
# Loads the matching rows, releases the connection, then yields:
# the block may run other queries, and break stops early
User.where(active: true).each { |user| puts user.name }

# Loads 500 rows per query, paging by primary key, and keeps none
User.where(active: true).find_each(batch_size: 500) { |user| user.touch }
# SELECT ... WHERE users.active = ? ORDER BY users.id ASC LIMIT ?
```

A relation is `Enumerable`: `map`, `select { }`, `group_by { }`, `sum { }`, `each_slice` and the rest work on it. The
first iteration (or `to_a`, or `load`) reads the rows and keeps them on that relation, so later iteration runs no
query; `loaded?` tells, `reload` reads them again. A chain call (`where`, `order_by`, `limit` ...) returns a new,
unloaded relation.

```crystal
active = User.where(active: true).order_by(name: :asc)
active.map(&.email)                      # one SELECT
active.select { |user| user.admin? }     # no query: the rows are loaded
active.reload.size                       # SELECT again, then the loaded count
```

Without a block a method keeps its SQL meaning; with a block it works on the loaded records:

| Call | Without a block (SQL) | With a block (in memory) |
| :--- | :--- | :--- |
| `count` | `count`, `count(:email)`: a `COUNT` query, always | `count { \|u\| u.admin? }` |
| `sum`, `min`, `max` | `sum(:age)`: an aggregate query | `sum(&.age)` |
| `find` | `find(id)`, `find(ids)`: by primary key | `find { \|u\| u.age > 30 }` |
| `select` | `select(:id, :name)`: the columns read | `select { \|u\| u.admin? }` |
| `group_by` | deprecated, see `group` | `group_by(&.role)` |

`size`, `empty?`, `any?`, `many?`, `first(n)`, `last(n)`, `first?` and `includes?(record)` answer from the loaded rows when
there are some, and with a `COUNT`, `EXISTS` or `LIMIT` query otherwise (`includes?` compares primary keys, and reads
the rows when a limit, offset or grouping decides which rows there are). `count`, and `first` and `last` without a number, always query.
`update_all` and `delete_all` drop the loaded rows, so the next read sees the change. The rows a relation keeps are
the objects it yields: a relation is a short-lived value, not a cache to share between fibers or keep for later.

## Find or Create

```crystal
# Find, or build a new unsaved record (the model needs an initializer that takes no argument)
user = User.find_or_initialize_by(email: "ada@example.com")
user.name = "Ada" if user.new_record?
user.save!                        # validations and callbacks run

# Looks up by all the given attributes and inserts only those, as create! does, when nothing matches
user = User.find_or_create_by(email: "ada@example.com", name: "Ada")
# SELECT ... WHERE (users.email = ?) AND (users.name = ?) LIMIT ?
# INSERT INTO users (email, name) VALUES (?, ?)

# The record also takes the relation's equality conditions and the create_with attributes
User.where(role: "admin").create_with(active: true).find_or_create_by(email: "root@example.com")
# INSERT INTO users (role, active, email) ...

# Inserts first; when a unique index refuses the row, reads the existing one instead
User.create_with(name: "Ada").create_or_find_by(email: "ada@example.com")
```

`find_or_create_by` reads, then inserts: two callers can both miss and both insert. `create_or_find_by` inserts in a
savepoint and reads only after a `CQL::RecordNotUnique`, so it needs a unique index on the attributes; it raises the
error again when no row matches the relation and the attributes (a row outside a scope, or a conflict on another
unique column). On a lent connection (`Model.on(connection)`) with no CQL transaction open it runs without a savepoint.
Columns the attributes leave out get their database defaults, and the stored row is read back. Neither runs validations or callbacks; use
`find_or_initialize_by` and `save!` when the rules must hold. On a model with a `default_scope`, the new record
takes the scope's equality conditions (`where(published: true)` gives `published: true`).

## Read Values Without Records

Name the columns in a block and the compiler types the result from the model's properties; a nullable property
reads as `T?`, and a joined model's columns are reached by its association:

<!-- docs-check: setup
class User
  property nickname : String?
end
-->

<!-- docs-check: new-program -->
```crystal
User.where(active: true).pluck { email }            # => Array(String)
User.order_by(id: :asc).pluck { {id, nickname} }    # => Array({Int64, String?})
# SELECT users.id AS pluck_0, users.nickname AS pluck_1 FROM users ORDER BY users.id ASC
Post.joins(:user).pluck { {title, user.name} }      # => Array({String, String})
Post.left_joins(:user).pluck { {title, user.name.nullable} } # => Array({String, String?})
User.order_by(id: :desc).pick { {id, email} }       # => {Int64, String}? (the newest row)
```

After `left_joins`, a row with no match reads NULL in the joined columns: mark them `.nullable`, or the read raises
`DB::Error` naming the fix. The block's columns replace any earlier `select`.

The `Symbol` forms name the result type with `as:`:

```crystal
User.where(active: true).pluck(:email, as: String)  # => ["ada@example.com", ...]
# SELECT users.email FROM users WHERE users.active = ?
User.order_by(id: :desc).pick(:id, as: Int64)          # => Int64? (the newest id)
User.where(active: true).ids                        # => Array(Int64)
```

## See Also

- [Filter with Where Clauses](filter-records.md)
- [Write Typed Queries](typed-where-dsl.md)
- [Build Complex Queries](complex-queries.md)
- [Paginate Results](pagination.md)
- [Define a Model](../models/define-model.md)
