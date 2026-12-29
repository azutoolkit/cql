---
description: "Make a model remember its saved values, so it reports what changed and update! and save send only those columns."
---

# Track Changes and Update Only Changed Columns

## Enable Dirty Tracking

```crystal
class User
  include CQL::ActiveRecord::Model(Int64)
  include CQL::ActiveRecord::DirtyTracking   # after Model, or compilation fails

  property name : String = ""
  property email : String = ""
  property age : Int32 = 0
  property created_at : Time?
  property updated_at : Time?

  def initialize
  end
end
```

Without the module, `update!` and `save` write every column of the record.

## Inspect Changes

```crystal
user = User.find_by!(name: "Ada")  # loaded, created and saved records start clean
user.changed?                      # => false

user.name = "Ada Lovelace"
user.changed?                      # => true
user.attribute_changed?(:name)     # => true
user.attribute_changed?(:email)    # => false
user.changes                       # => {:name => {"Ada", "Ada Lovelace"}}
user.changed_columns               # => {:name => "Ada Lovelace"}, what an UPDATE would set

user.name = "Ada"
user.changed?                      # => false: back to the saved value
```

Changes are found by comparing values, so setters, `attributes(...)` and instance variable writes all count. A record that was never loaded or saved (`User.new`) counts every attribute as changed. Attributes are named by column, so ask about a property mapped with `@[DB::Field(key: "...")]` by its column name.

```crystal
user.age = 37
user.will_save_change_to?(:age)           # => true; raises for an unknown name
user.attribute_change_to_be_saved(:age)   # => {36, 37}
user.attribute_was(:age)                  # => 36, as last loaded or saved (also attribute_in_database)

user.restore_attributes(:age)             # puts back the saved value of :age
user.restore_attributes                   # puts back every attribute (never the primary key)
```

These methods raise `ArgumentError` for a name the model has no attribute for, listing the ones it has. `restore_attributes` raises for a record never loaded or saved: it has no saved values.

## See What the Last Save Changed

```crystal
user.name = "Ada Lovelace"
user.save
user.saved_changes                     # => {:name => {"Ada", "Ada Lovelace"}, :updated_at => {..., ...}}
user.saved_change_to?(:name)           # => true
user.saved_change(:name)               # => {"Ada", "Ada Lovelace"}
user.attribute_before_last_save(:name) # => "Ada"
```

`save`, `save!`, `update!` and the instance `create!` keep what they wrote (`User.create!(**fields)` reads the row back, so its record has none); an insert lists the new id and every value that is not nil, with `nil` as the old value. A save that changed nothing leaves `saved_changes` empty; a failed save and a write in place (`increment!`, `update_columns`) leave it as it was. A write in place that rolls back leaves its columns changed on a class model, so the next save sends them. A rolled-back save of a class model puts back the previous `saved_changes` (a struct model keeps the rolled-back changes: call `reload!`). `reload!` and `clear_changes_information` empty it.

## Save Only What Changed

```crystal
user = User.find!(1)
user.age = 37
user.save        # UPDATE users SET age = ?, updated_at = ? WHERE users.id = ?

user.save        # nothing changed: no UPDATE, updated_at kept; callbacks still run
user.update!(email: "ada@example.com") # UPDATE users SET email = ? WHERE users.id = ?
```

A column another writer changed meanwhile is left as they wrote it. After a successful save the record is clean again, except for what an `after_save` or `after_create` callback changed, which the next `save` sends. When a `before_save` callback changes an otherwise clean record, its `UPDATE` is stamped as usual. `reload!`, `clear_changes!` and `clear_changes_information` also leave the record clean, and `touch` leaves the columns it wrote clean.

{% hint style="warning" %}
The saved values are what this record last loaded or saved. After a rolled-back transaction, or a write through another record, `User.update!(id, ...)` or raw SQL, call `reload!` before changing and saving it again.
{% endhint %}

## Combine With Other Modules

<!-- docs-check: new-program -->
```crystal
class User
  include CQL::ActiveRecord::Model(Int64)
  include CQL::ActiveRecord::OptimisticLocking
  include CQL::ActiveRecord::SoftDeletable     # either order with DirtyTracking
  include CQL::ActiveRecord::DirtyTracking
  # ...
end
```

- **Optimistic locking:** a changed record's `update!` still sends every column, because the version check covers the whole row, and leaves the record clean. An unchanged one sends nothing and keeps its version.
- **Soft deletes:** `delete!` and `restore!` write `deleted_at` themselves, so `changes` may list it until the next `save` or `reload!`.

Each tracked record keeps a copy of its column values (one hash), so loading many of them allocates more than untracked records do.

## See Also

- [Update Records](../data-operations/update.md)
- [Add Optimistic Locking](optimistic-locking.md)
- [Implement Soft Deletes](soft-delete.md)
- [Use Timestamps](timestamps.md)
- [Use Callbacks](use-callbacks.md)
