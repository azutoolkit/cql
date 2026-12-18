---
description: "The lifecycle callback macros, the around_* and commit forms, the order they run in, and which persistence calls run them."
---

# Callback Hooks Reference

Every callback names an instance method (private ones too); there are no block forms. Each macro takes
`if: :method` and `unless: :method`, and the validation and save callbacks (`before_validation`, `after_validation`,
`before_save`, `after_save`, `around_save`) also take `on: :create` or `on: :update`, which runs them for that kind of
save only; `after_commit` and `after_rollback` take `on: :create`, `on: :update` or `on: :destroy`.

## Macros

| Macro | Runs | `false` halts |
| :--- | :--- | :--- |
| **`before_validation :method`** | First in every `save` | `save` returns `false` before validating |
| **`after_validation :method`** | After the rules pass; it does not run for an invalid record | `save` returns `false` |
| **`before_save :method`** | After validation passes, for inserts and updates | `save` returns `false` |
| **`before_create :method`** | After `before_save`, new records only | `save` returns `false` |
| **`before_update :method`** | After `before_save`, records with an id only | `save` returns `false` |
| **`after_create :method`** | After the INSERT | later `after_create` callbacks only |
| **`after_update :method`** | After the UPDATE | later `after_update` callbacks only |
| **`after_save :method`** | Last in `save`, after `after_create` / `after_update` | later `after_save` callbacks only |
| **`before_destroy :method`** | First in the instance `delete!` (and soft-delete `delete!` / `force_delete!`) | `delete!` returns `false`; nothing is deleted |
| **`after_destroy :method`** | After a DELETE that removed a row, before `id` is cleared | later `after_destroy` callbacks only |
| **`around_save :method`** | Around the write and its `after_create` / `after_update`, inside the save's transaction | not yielding: `save` returns `false`, nothing is written |
| **`around_create :method`** | Around the INSERT alone | not yielding: `save` returns `false` |
| **`around_update :method`** | Around the UPDATE alone | not yielding: `save` returns `false` |
| **`around_destroy :method`** | Around the DELETE (soft delete: the UPDATE of `deleted_at`), after `before_destroy` | not yielding: `delete!` returns `false`; nothing is deleted |
| **`after_commit :method`** | Once the outermost transaction around a `save` or `delete!` commits (at once, after `after_save` / `after_destroy`, when there is none) | later `after_commit` callbacks of the record only |
| **`after_rollback :method`** | When the transaction (or savepoint) around a `save` or `delete!` rolls back, after CQL restored the record | later `after_rollback` callbacks of the record only |

An `around_*` method takes a block and yields once to run what it wraps:

<!-- docs-check: setup
require "cql"
require "sqlite3"

AppDB = CQL::Schema.define(:app_db, adapter: CQL::Adapter::SQLite, uri: "sqlite3://./app.db") do
  table :posts do
    primary :id, Int64, auto_increment: true
    text :title
    text :slug
    boolean :published, default: false
    timestamp :published_at, null: true
  end
end

class Article
  include CQL::ActiveRecord::Model(Int64)
  db_context AppDB, :posts
end
-->

<!-- docs-check: in="class Article" -->
```crystal
around_save :measure

private def measure(&)
  started = Time.instant
  yield
  Log.info { "saved in #{Time.instant - started}" }
end
```

Several around callbacks of one event nest: the first declared (the parent's, in a subclass) is outermost. A method
that does not yield stops the operation: `save` returns `false` (`save!` raises `CQL::RecordNotSaved`) and no later
callback of the save runs. An exception raised after the yield rolls the write back. Yield once: yielding twice
writes twice.

## Commit and rollback callbacks

`after_commit` runs once the data is durable, so it is the place for mail, jobs and messages to other processes.
Inside a transaction of yours it waits for your outermost `COMMIT`; a savepoint that commits hands it on. It does not
run when that transaction rolls back, after a `COMMIT` whose outcome is unknown, or inside a transaction CQL did not
begin (a record bound to a lent `DB::Transaction`, `AppDB.transaction(tx)`). An exception from it is logged, not
raised, and skips the record's later `after_commit` callbacks: the data is already committed. Each `save` queues
its own, so a record saved twice in one transaction runs them twice. After a delete they run with the record's id
given back, and clear it again. A savepoint you end with `tx.rollback` cannot be told from one you commit: roll a
savepoint back by raising (`DB::Rollback` included), or its `after_commit` callbacks run with the outer commit.
`restore!` runs no commit or rollback callbacks.

`after_rollback` runs when the transaction or savepoint around the write rolls back (an `after_*` callback that raised,
`DB::Rollback`, your own transaction failing), after CQL restored the record (`id` cleared for an insert, back for a
delete). An exception from it is logged too. Both run for the kinds of write their `on:` names, and for all three
without it. `AppDB.on_commit { }` registers such a block yourself.

Several callbacks for one event run in the order they are declared.

<details>
<summary>A model that declares the ten before/after callbacks</summary>

```crystal
class Post
  include CQL::ActiveRecord::Model(Int64)

  property title : String = ""
  property slug : String = ""
  property published : Bool = false
  property published_at : Time?

  before_validation :strip_title      # @title = @title.strip
  after_validation :log_attempt       # runs once the rules pass
  before_save :set_slug               # inserts and updates
  before_create :default_title        # inserts only
  before_update :stamp_publish        # updates only
  after_create :log_created
  after_update :log_updated
  after_save :log_saved
  before_destroy :keep_published      # false keeps the row
  after_destroy :log_destroyed

  def initialize(@title : String = "")
  end

  private def strip_title
    @title = @title.strip
    true
  end

  private def log_attempt
    puts "validating post #{@title}"
    true
  end

  private def set_slug
    @slug = @title.downcase.gsub(/[^a-z0-9]+/, "-")
    true
  end

  private def default_title
    @title = "Untitled" if @title.empty?
    true
  end

  private def stamp_publish
    @published_at ||= Time.utc if @published
    true
  end

  private def log_created
    puts "created post #{@id}"
    true
  end

  private def log_updated
    puts "updated post #{@id}"
    true
  end

  private def log_saved
    puts "saved post #{@id}"
    true
  end

  private def keep_published
    !@published
  end

  private def log_destroyed
    puts "deleted post #{@id}"
    true
  end
end
```

</details>

<!-- docs-check: setup
class Post
  db_context AppDB, :posts
end
-->

## Order

| Step | `save` on a new record | `save` on a record with an id | `delete!` |
| :--- | :--- | :--- | :--- |
| 0 | timestamps set | timestamps set | `dependent: :restrict_with_error` check (raises `RelationError`) |
| 1 | `before_validation` | `before_validation` | `before_destroy` |
| 2 | validation rules (`save` returns `false`, `save!` raises `ValidationError`, when invalid) | validation rules | `DELETE` (with `dependent:` handling), inside `around_destroy` |
| 3 | `after_validation` | `after_validation` | `after_destroy` |
| 4 | `before_save` | `before_save` | `id` cleared |
| 5 | `before_create` | `before_update` | |
| 6 | `around_save` opens, then `around_create` around the `INSERT` | `around_save` opens, then `around_update` around the `UPDATE` | |
| 7 | `after_create`, then `around_save` closes | `after_update`, then `around_save` closes | |
| 8 | `after_save` | `after_save` | |

Unlike Rails, `around_save` opens after `before_create` / `before_update`, not before: all `before_*` callbacks run
before the save's transaction, and the `around_*` ones inside it.

```crystal
post = Post.new("  Hello  ")
post.save    # before_validation, after_validation, before_save, before_create, after_create, after_save
post.save    # before_validation, after_validation, before_save, before_update, after_update, after_save
post.delete! # before_destroy, after_destroy
```

Within one event, callbacks run in declaration order. In a model subclass the parent's callbacks of the event run first, then the subclass's; the parent never runs a subclass's. Validation rules, validators and `dependent:` associations follow the same rule. A subclass's class-level queries (`Admin.where(...)`) read `Admin` records, so a bulk `delete_all` through them applies the subclass's callbacks and `dependent:` associations.

## Which calls run callbacks

| Call | Callbacks | Validates |
| :--- | :--- | :--- |
| `record.save`, `record.save!` | save callbacks | yes (`save` returns `false`, `save!` raises `ValidationError`) |
| `has_many` `collection << record`, `collection.create(record)`, `create_<name>` with a saved record | save callbacks (through `save!`) | yes |
| `record.delete!`; soft-delete `delete!`, `force_delete!` | destroy callbacks | no |
| `Post.where(...).delete_all` when the model declares destroy callbacks, `dependent:` or `many_to_many` | each record's destroy callbacks, in one transaction; records are loaded 500 at a time (`delete_all(batch_size: 100)`), in the query's order | no |
| `has_many` / `has_one ..., dependent: :destroy` | the child's destroy callbacks | no |
| `record.create!`, `collection.create(**attrs)` | none | yes |
| `Model.create!(**attrs)`, `Model.create!(record)`, `collection.create(record)` and `collection << record` with a new record | none | no |
| `record.update!`, `Model.update!(id, attrs)`, `Model.update_by`, `Model.update_all` | none | no |
| `Model.delete!(id)`, `Model.delete_by!`, `Model.delete_all`, `Post.where(...).delete_all` otherwise | none | no |
| `record.touch`, `restore!`, `insert_all`, `upsert_all` | none | no |

## Return values

| Callback returns | Effect |
| :--- | :--- |
| `false` from a `before_*` or `after_validation` | `save` returns `false` and `save!` raises `CQL::RecordNotSaved`; `delete!` returns `false`. Nothing is added to `errors`. |
| `errors.add` in `before_validation` or `after_validation` | `save` returns `false` and `save!` raises `CQL::RecordInvalid`, as a failed rule does. In `before_save` and later it does not stop the save. |
| `false` from an `after_*` | The remaining callbacks of that event are skipped; the next event still runs (`after_save` follows a halted `after_create`). The database change stays. |
| anything else, including `nil` | The chain continues. Return `true` explicitly so a trailing `false` cannot halt by accident. |

Steps 6 to 8 of `save` run in one transaction, a savepoint when one is already open, and so do steps 2 and 3 of
`delete!` (an `after_destroy` that raises puts the row back). An exception from `after_create`, `after_update` or `after_save` rolls the `INSERT` or `UPDATE` back and propagates; `DB::Rollback` rolls it back and makes `save` return `false` (`save!` raises `CQL::RecordNotSaved`). The `before_*` callbacks run before that transaction opens. A `DB::Rollback` from one of these callbacks ends at the save's own transaction: to abort a transaction of yours around the `save`, raise another exception. The timestamps `save` set stay on the record. A record bound to a bare `DB::Connection` (`Model.on(connection)`) is written without that transaction, because CQL cannot see whether the connection is already in one; bind the `DB::Transaction` to get the savepoint. There an exception from an after callback, `DB::Rollback` included, goes to the caller with the row still written in the connection's transaction.

## Helper methods

| Method | Returns | Behavior |
| :--- | :--- | :--- |
| `record.run_callbacks(type : Symbol, context : Symbol? = nil)` | `Bool` | Runs the callbacks for one event (`:before_save`, ...), checking each one's `if:` / `unless:`; `false` when one returned `false`. With a context (`:create` or `:update`) an `on:` callback runs only for its own; without one, `on:` callbacks run too. |
| `record.run_around_callbacks(type : Symbol, context : Symbol? = nil, &)` | `Bool` | Runs the block inside the `around_*` callbacks of one event (`:around_save`, ...), checking `if:` / `unless:` / `on:`; `false` when one did not yield. Another symbol raises `ArgumentError`. |
| `record.run_destroy_callbacks`, `record.run_after_destroy_callbacks` | `Bool` | `before_destroy` / `after_destroy`. |
| `Model.destroy_callbacks?` | `Bool` | `true` when the model declares `before_destroy`, `after_destroy` or `around_destroy`, or an `after_commit` / `after_rollback` that runs for a destroy. |

```crystal
post.run_callbacks(:before_save) # => true
Post.destroy_callbacks?          # => true
```

## See Also

- [Use Callbacks](../../how-to/models/use-callbacks.md)
- [Track Changes (DirtyTracking)](../../how-to/models/dirty-tracking.md)
- [Validation Options](validation-options.md)
- [Error Codes](../error-codes.md)
