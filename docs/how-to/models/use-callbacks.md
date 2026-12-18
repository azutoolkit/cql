---
description: "Register methods that CQL runs before or after a record is validated, saved or deleted."
---

# Use Callbacks

## Register Callbacks

```crystal
class User
  include CQL::ActiveRecord::Model(Int64)

  property name : String = ""
  property email : String = ""
  property slug : String = ""
  property status : String = "active"

  before_validation :normalize_email   # derived values that must pass validation
  before_save :set_slug                # several per event run in declaration order
  before_save :reject_banned
  after_create :send_welcome_email

  validate :email, presence: true

  def initialize
  end

  def initialize(@name : String, @email : String)
  end

  private def normalize_email
    @email = @email.downcase.strip   # any value but false continues
  end

  private def set_slug
    @slug = @name.downcase.gsub(/[^a-z0-9]+/, "-").strip('-')
  end

  private def reject_banned
    @status != "banned"              # false halts: save returns false
  end

  private def send_welcome_email
    puts "Welcome, #{@email}"
  end
end

user = User.new("Ada Lovelace", " ADA@EXAMPLE.COM ")
user.save     # => true, prints "Welcome, ada@example.com"
user.email    # => "ada@example.com"
user.slug     # => "ada-lovelace"
```

The macros are `before_validation`, `after_validation`, `before_save`, `after_save`, `before_create`, `after_create`, `before_update`, `after_update`, `before_destroy` and `after_destroy`, the wrapping forms `around_save`, `around_create`, `around_update` and `around_destroy`, and `after_commit` and `after_rollback`. Each takes one method name (the method may be private) and the options below.

## Run a Callback Only Sometimes

<!-- docs-check: setup
class Article
  include CQL::ActiveRecord::Model(Int64)
  db_context AppDB, :posts

  def published?; true; end
  def draft?; false; end
  def notify_followers; end
  def refresh_cache; end
  def send_welcome; end
  def log_change; end
end
-->

<!-- docs-check: in="class Article" -->
```crystal
before_save :notify_followers, if: :published?
before_save :refresh_cache, unless: :draft?
after_save :send_welcome, on: :create   # the insert only
after_save :log_change, on: :update     # updates only
```

`if:` and `unless:` name a method that is called when the event comes; every macro takes them. `on:` is for
`before_validation`, `after_validation`, `before_save`, `after_save` and `around_save`, which run for both kinds of save; any other
option, an `on:` other than `:create` or `:update`, or a condition that is not a method name fails at compile time.

## Know the Order

```text
save, new record           save, persisted record     record.delete!
1. before_validation       1. before_validation       1. before_destroy
2. validations             2. validations             2. DELETE (soft delete: UPDATE deleted_at)
3. after_validation        3. after_validation        3. after_destroy, if a row was deleted
4. before_save             4. before_save
5. before_create           5. before_update
6. INSERT                  6. UPDATE
7. after_create            7. after_update
8. after_save              8. after_save
```

`after_validation` runs only once the validations pass. A value set in `before_save`, `before_create` or `before_update` is not validated, so set derived values in `before_validation`. `save` stamps `created_at`/`updated_at` before step 1.

## Halt a Save

```crystal
user = User.new("Mallory", "mallory@example.com")
user.status = "banned"

user.save         # => false: reject_banned returned false, nothing is written
user.persisted?   # => false
user.errors.empty? # => true (a halt adds no error)
user.save!        # raises CQL::RecordNotSaved: Failed to save the record
```

Only `false` halts; `nil` continues. A `false` from an `after_*` callback skips the later callbacks of that event, but the row is already written.

To undo the write from an `after_create`, `after_update` or `after_save`, raise: `save` runs the write and those callbacks in one transaction (a savepoint inside a transaction of yours), so the exception rolls the row back before it reaches the caller. `raise DB::Rollback.new` rolls back without an exception: `save` returns `false` and `save!` raises `CQL::RecordNotSaved`.

{% hint style="warning" %}
These callbacks run before `COMMIT`, and a transaction of yours around the `save` can still roll back after them. Send mail, enqueue jobs and notify other processes from `after_commit`, below.
{% endhint %}

## Act Once the Write Is Committed

<!-- docs-check: setup
class User
  private def forget_pending_upload; end
end
account = User.new
-->

```crystal
class User
  after_commit :send_welcome_email, on: :create   # after COMMIT; never if it rolls back
  after_rollback :forget_pending_upload
end

AppDB.transaction do
  user.save!        # send_welcome_email waits for this block's COMMIT
  account.save!
end
```

`after_commit` runs once the outermost transaction commits, or right after `save` / `delete!` when there is none.
`after_rollback` runs when that transaction (or a savepoint around the write) rolls back. `on:` takes `:create`,
`:update` or `:destroy`. Exceptions from either are logged, not raised. They do not run for a record bound to a
`DB::Transaction` you began yourself: CQL cannot see that commit.

## Wrap the Write

An `around_*` callback is a method that takes a block and yields to run the write it wraps:

```crystal
class User
  around_save :log_timing
  around_destroy :keep_audit_row

  private def log_timing(&)
    started = Time.instant
    yield                         # the INSERT or UPDATE and its after_create / after_update
    Log.info { "user #{id} saved in #{Time.instant - started}" }
  end

  private def keep_audit_row(&)
    yield unless legal_hold?      # not yielding stops the delete: delete! returns false
  end
end
```

`around_save` runs inside the save's transaction, after every `before_*` callback, and wraps `around_create` or
`around_update`, which wrap the `INSERT` or `UPDATE` alone. A method that does not yield stops the save (`save` returns
`false`); an exception after the yield rolls the write back. In a subclass the parent's around callbacks are the
outer ones.

## Callbacks in a Subclass

A subclass of a model keeps its own callbacks. Saving it runs the parent's callbacks of each event first, then its own; saving the parent never runs a subclass's.

```crystal
class Admin < User
  before_save :log_admin_change   # runs after User's before_save callbacks, for admins only
end
```

## Know What Skips Callbacks

`save`, `save!` and the instance `delete!` (soft delete: `delete!`, `force_delete!`) run callbacks. `create!`, `update!`, `touch` and most class-level writes skip them; the [Callback Hooks Reference](../../reference/api/callback-hooks.md) lists every call.

{% hint style="info" %}
`created_at` and `updated_at` need no callback: `save` sets them (see [Use Timestamps](timestamps.md)).
{% endhint %}

## See Also

- [Callback Hooks Reference](../../reference/api/callback-hooks.md)
- [Add Validations](add-validations.md)
- [Implement Soft Deletes](soft-delete.md)
- [Use Timestamps](timestamps.md)
- [Define a Model](define-model.md)
