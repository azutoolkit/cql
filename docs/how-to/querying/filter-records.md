---
description: "Filter model queries with hash conditions, typed blocks and SQL fragments; every value is bound as a parameter."
---

# Filter with Where Clauses

## Match Values

<!-- docs-check: setup
class User
  property role : String?
  property deleted_at : Time?
end

class Post
  property published : Bool = false
end

user = User.find!(1)
-->

```crystal
User.where(active: true).all
# SELECT users.id, ... FROM users WHERE users.active = ?

User.where(active: true, role: "admin").all        # ... WHERE (users.active = ?) AND (users.role = ?)
User.where(active: true).where(role: "admin").all  # chained calls are ANDed the same way
User.where(age: 18..65).all                        # ... WHERE users.age BETWEEN ? AND ?
User.where(age: 18...65).all                       # ... WHERE (users.age >= ?) AND (users.age < ?)
User.where(age: 18..).all                          # ... WHERE users.age >= ?
User.where(role: ["admin", "moderator"]).all       # ... WHERE users.role IN (?, ?)
User.where(role: [] of String).all                 # ... WHERE 1 = 0: an empty list matches no row
User.where(role: ["admin", nil]).all               # ... WHERE (users.role IN (?) OR users.role IS NULL)
User.where(deleted_at: nil).all                    # ... WHERE users.deleted_at IS NULL
```

{% hint style="warning" %}
A `nil` value in `where`, `find_by`, `exists?`, `delete_by!` or `update_by`, or compared with `==` in any `where` block (models, `AppDB.query`, `update.where`, `delete.where`, `eq(nil)`), matches the rows whose column is NULL; `!= nil` and `neq(nil)` emit `IS NOT NULL`. Reject a `nil` that comes from untrusted input before you filter on it.
{% endhint %}

## Compare with a Block

Inside the block, bare names are the model's typed columns, so `age > "old"` or an unknown column fails to compile. Parenthesise each comparison, because `&` and `|` bind tighter than `==` in Crystal:

```crystal
User.where { age >= 18 }.all                           # ... WHERE users.age >= ?
User.where { created_at > 1.week.ago }.all
User.where { deleted_at != nil }.all                   # ... WHERE users.deleted_at IS NOT NULL

User.where { (role == "admin") | (role == "moderator") }.all
# ... WHERE (users.role = ?) OR (users.role = ?)

User.where(active: true).where { age > 18 }.all
# ... WHERE (users.active = ?) AND (users.age > ?)
```

`in`, `between`, `null`, `.not` and the other operators are listed in [Write Typed Queries](typed-where-dsl.md#use-the-operators).

## Exclude Records

`where` with no arguments starts a negated condition. The pairs are ANDed, then negated, so a row is left out only when
it matches all of them:

```crystal
User.where.not(role: "guest")                  # ... WHERE NOT (users.role = ?)
User.where.not(role: "guest", active: false)   # ... WHERE NOT ((users.role = ?) AND (users.active = ?))
User.where.not(deleted_at: nil)                # ... WHERE NOT (users.deleted_at IS NULL)
User.where.not { (age < 18) | (role == "guest") }
```

{% hint style="warning" %}
SQL's `NOT` does not select NULLs: `where.not(role: "guest")` leaves out the rows whose `role` is NULL too. Add them
back with `.or(User.where(role: nil))` when you want them.
{% endhint %}

## Replace Part of a Query

`rewhere` replaces the conditions on the named columns (a `default_scope`'s included, and a `where.not` that tests
nothing but those columns) and keeps the others: raw SQL fragments, OR groups and column-to-column comparisons stay. `reselect`, `regroup` and `reorder` replace the selected columns, the grouping and
the order; `only` keeps the named parts and drops the rest, `unscope` drops the named ones:

```crystal
User.where(role: "admin").where { age > 18 }.rewhere(role: "guest")
# ... WHERE (users.age > ?) AND (users.role = ?)
Post.rewhere(published: false)           # the drafts a default_scope { where(published: true) } hides
User.select(:id).reselect(:name)         # SELECT users.name FROM users
User.where(active: true).order_by(name: :asc).limit(5).only(:where)   # ... WHERE users.active = ?
```

{% hint style="warning" %}
`only` without `:where`, and `unscope(:where)`, drop every condition, the soft-delete filter and `none` included.
{% endhint %}

## Read Records You Must Not Change

`readonly` marks every record the relation reads: saving, updating, touching, deleting or restoring one raises
`CQL::ReadOnlyRecord`, and the row stays as it was. The relation also refuses `update_all` and `delete_all`.
`reload!` still works.

```crystal
report = User.readonly.where(active: true).to_a
report.first.readonly?         # => true
report.first.save              # raises CQL::ReadOnlyRecord
User.readonly.readonly(false)  # records writable again
user.readonly!                 # mark one record
```

The mark survives chain calls, `unscope`, `only`, and `merge`, `or` and `and` from either side. Records loaded by
`preload` or read through an association are not marked, and writes through a read-only owner
(`post.comments.create(...)`) are allowed.

## Combine Two Relations

`or` and `and` join the conditions of two relations of the same model. The relations may differ only in their `where`
and `having`; anything else (joins, order, limit, preload) raises `ArgumentError`, so build those on the result.
WHERE and HAVING are combined each on its own: `a.or(b)` is `(a's WHERE) OR (b's WHERE)`, then the same for HAVING.

```crystal
User.where(role: "admin").or(User.where { age > 65 }).order_by(name: :asc)
# ... WHERE (users.role = ?) OR (users.age > ?) ORDER BY users.name ASC
User.where { age > 18 }.and(User.where.not(role: "guest"))
```

A side with no condition selects every row, so `x.or(User.query)` has no condition either.

## Match Patterns

```crystal
User.where { name.like("%ada%") }.all          # ... WHERE users.name LIKE ?
User.where { email.like("%@example.com") }.all
User.where { name.not_like("test%") }.all      # ... WHERE users.name NOT LIKE ?
User.where { name.eq_ignore_case("ada") }.all   # LOWER(name) = LOWER(?)
User.where { name.ilike("%ADA%") }.all         # case-insensitive:
# SQLite, MySQL: LOWER(users.name) LIKE LOWER(?)   PostgreSQL, CockroachDB: users.name ILIKE $1
User.where { name.not_ilike("%ADA%") }.all     # NOT LIKE on SQLite and MySQL, NOT ILIKE on PostgreSQL

User.where { name.contains("50%_off") }.all    # ... WHERE users.name LIKE ? ESCAPE '!'   params: ["%50!%!_off%"]
User.where { name.starts_with("Ada") }.all     # params: ["Ada%"]
User.where { email.ends_with("@example.com") }.all
```

{% hint style="warning" %}
`like` treats `%` and `_` in its pattern as wildcards, so pass search text a user typed to `contains`, `starts_with` or `ends_with`, which match them literally and raise `ArgumentError` on a NUL in the text. Case sensitivity follows the database's LIKE: SQLite and MySQL's default collations ignore case.
{% endhint %}

## Add a SQL Fragment

```crystal
# ❌ ArgumentError: Cannot mix ? and :name placeholders in one fragment
User.where("lower(email) = ? AND age > :age", "ada@example.com", age: 18)

# ✅ Positional ? values, in order
User.where("lower(email) = ? AND age > ?", "ada@example.com", 18).all

# ✅ Named :name values
User.where("lower(email) = :email AND age > :age", email: "ada@example.com", age: 18).all
# ... WHERE lower(email) = ? AND age > ?   params: ["ada@example.com", 18]
```

The fragment itself must be a literal you wrote; see [Use Raw SQL Fragments Safely](../advanced-sql/raw-fragments.md).

## Order, Limit and Count

```crystal
User.where(active: true).order_by(created_at: :desc).limit(10).all
# ... WHERE users.active = ? ORDER BY users.created_at DESC LIMIT ?

User.where(active: true).count # SELECT COUNT(*) FROM users WHERE users.active = ?
```

## See Also

- [Write Typed Queries](typed-where-dsl.md)
- [Find Records](find-records.md)
- [Build Complex Queries](complex-queries.md)
- [Create Query Scopes](scopes.md)
- [Use Raw SQL Fragments Safely](../advanced-sql/raw-fragments.md)
