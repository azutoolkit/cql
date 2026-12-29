---
description: "Delete one record with its callbacks, or many rows with one statement."
---

# Delete Records

## Delete One Record

```crystal
user = User.find!(1)
user.delete!     # => true
# DELETE FROM users WHERE users.id = ?
user.id          # => nil, cleared after the delete
user.destroyed?  # => true
user.delete!     # => false: no id any more

User.find(1)     # => nil
```

`delete!` runs `before_destroy` / `around_destroy` / `after_destroy` (the delete and `after_destroy` in one transaction, so an `after_destroy` that raises puts the row back) and the associations' `dependent:` strategies. It returns `false` when the record has no id, a `before_destroy` callback returns `false`, an `around_destroy` does not yield, or no row matched. A `restrict_with_error` association that has records raises and deletes nothing. On a model with [`optimistic_locking`](../models/optimistic-locking.md), a stale version or a row already gone raises `CQL::OptimisticLockError` instead of returning `false`.

## Delete Without Loading Records

```crystal
User.delete!(1)                    # => DB::ExecResult; DELETE FROM users WHERE users.id = ?
User.delete_by!(email: "a@x.com")  # => DB::ExecResult
Comment.delete_all                 # => DB::ExecResult; DELETE FROM comments (every row)
```

These run no callbacks and no `dependent:` strategies.

## Delete the Rows a Query Matches

```crystal
User.where(active: false).delete_all              # => 2 (Int64)
# SELECT users.id FROM users WHERE users.active = ?
# DELETE FROM users WHERE (users.active = ?) AND (users.id IN (?, ?))

Post.where { created_at < 1.year.ago }.delete_all
```

Without destroy callbacks or `dependent:` associations (or `many_to_many`), this reads the ids and deletes them with one `DELETE ... IN` per chunk of the bind limit, outside any transaction; wrap it in one if it must be all or nothing. Otherwise it loads each record and calls its `delete!`, all in one transaction, so callbacks and the [association strategies](../relationships/has-many.md#when-the-parent-is-deleted) run.

A row that another transaction changes after its id was read, so that it no longer matches:

- **In bulk**, it is kept and not counted, as for [`update_all`](update.md), which lists the queries that cannot check it.
- **Record by record**, it cannot change, as the rows are read `FOR UPDATE`. SQLite has no row locks: there the other
  write is refused, or in WAL mode this call raises `database is locked` and deletes nothing. A query with an outer
  join, `DISTINCT`, `GROUP BY`, a CTE or a sub-query in `FROM` reads without the lock, so such a row is deleted: run the
  call in a transaction at a stricter isolation level when that matters.

## Delete Children First

```crystal
User.transaction do
  user = User.find!(1)
  user.posts.delete_all   # => 2; DELETE FROM posts WHERE posts.user_id = ? (no callbacks)
  user.delete!
end

# Or refuse
user.posts.exists? ? puts("Cannot delete user with posts") : user.delete!
```

<!-- docs-check: in="AppDB.table :posts do" -->
```crystal
# Or let the database delete them: declare the key in the posts table block
foreign_key :user_id, references: :users, on_delete: :cascade
```

SQLite enforces foreign keys only when the connection enables them: `uri: "sqlite3://./app.db?foreign_keys=true"`.

{% hint style="info" %}
To keep rows and set a `deleted_at` timestamp instead, include `CQL::ActiveRecord::SoftDeletable`; see [Implement Soft Deletes](../models/soft-delete.md).
{% endhint %}

## See Also

- [Create Records](create.md)
- [Update Records](update.md)
- [Use Transactions](transactions.md)
- [Implement Soft Deletes](../models/soft-delete.md)
- [Set Up Has Many](../relationships/has-many.md)
