---
description: "Declare has_one on the model whose single related record holds the foreign key, such as a User with one Profile."
---

# Set Up Has One

## Declare the Association

```crystal
AppDB = CQL::Schema.define(:app_db, adapter: CQL::Adapter::SQLite, uri: "sqlite3://./app.db") do
  table :users do
    primary :id, Int64, auto_increment: true
    column :name, String
  end

  table :profiles do
    primary :id, Int64, auto_increment: true
    references :user, null: true, index: false
    column :bio, String, default: ""
    index :user_id, unique: true   # one profile per user
  end
end

class User
  include CQL::ActiveRecord::Model(Int64)

  property name : String = ""

  def initialize(@name : String = "")
  end

  has_one :profile, Profile, dependent: :destroy
end

class Profile
  include CQL::ActiveRecord::Model(Int64)

  property user_id : Int64?          # nilable even when the column is NOT NULL
  property bio : String = ""

  belongs_to :user, User

  def initialize(@bio : String = "")
  end
end
```

<!-- docs-check: skip reason="three alternative declarations of the same association; a model takes one (each checked by hand)" -->
```crystal
has_one :profile, Profile                  # foreign key user_id: owner name + _id (Blog::User -> user_id)
has_one :profile, Profile, :owner_id       # or foreign_key: :owner_id
has_one :profile, Profile, dependent: :nullify, cache: false
```

| Option | Default | Effect |
|---|---|---|
| `dependent:` | not declared | `:destroy`, `:delete` or `:nullify` (anything else fails to compile). Disposes of the old profile in `create_profile` and `delete_profile` (`:destroy` when not declared), and applies when the user is deleted. |
| `cache:` | `true` | The profile is cached on the user after the first read. With `false`, `preload(:profile)` silently skips it. |

The foreign key must be its own column: a foreign key that is also the target's primary key fails to compile, so declare `belongs_to` from the target instead. Declare it nilable, because `profile=`, `create_profile`, `delete_profile` and `clear_profile` assign `nil` to it.

## Read the Profile

```crystal
user = User.find!(1)
user.profile.try(&.bio)     # => "Hello" (Profile?, then cached; reload_profile reads again)

User.preload(:profile).all  # one extra query per chunk of the bind limit
```

The profile it reads, preloads or builds has its `user` set to `user` (no query to read it back), when `Profile` has one `belongs_to` with the same foreign key that leads back to `User`; `inverse_of: :name` names it and `inverse_of: false` turns it off, as for [has_many](has-many.md#reuse-the-owner-on-loaded-posts). A struct owner sets none.

`preload` raises `ArgumentError` when `Profile` has no foreign key attribute. A user with several profiles gets an arbitrary one, so keep the foreign key unique.

## Create, Update and Remove the Profile

```crystal
user = User.create!(name: "Ada")

Profile.create!(user_id: user.id!, bio: "Hello")    # set the foreign key directly
user.create_profile(bio: "Hello again")  # disposes of the old one per dependent:, validates, INSERTs, caches
user.build_profile(bio: "Draft")         # Profile.new(bio: "Draft") with user_id set; not saved
user.profile = Profile.new("Assigned")   # unlinks the old one (user_id = nil), then save!s this one

user.update_profile(bio: "Edited")       # update!, no validation; AssociationNotFound when there is none
user.delete_profile                      # => Bool, per dependent:
user.clear_profile                       # => Bool, sets user_id to nil and saves the profile
```

`create_profile` and the writer replace the old profile in one transaction: when the new one cannot be saved (it is
invalid, or the database refuses it), the error is raised and the user keeps the old profile, in the database and in
memory. On a sharded schema that holds while both profiles are on one shard.

## Save the Profile With a New User

`create_profile`, `build_profile` and the writer need a saved user. With `autosave: true` the writer and
`build_profile` hold the profile instead (`create_profile`, which inserts at once, still raises `UnsavedRecord` on a
new user), and `save` saves it after the user, in the same transaction, pointed at the user's new id:

<!-- docs-check: setup
require "cql"
AppDB = CQL::Schema.define(:app_db, adapter: CQL::Adapter::SQLite, uri: "sqlite3://./app.db") do
  table :users do
    primary :id, Int64, auto_increment: true
    column :name, String
  end
  table :profiles do
    primary :id, Int64, auto_increment: true
    column :user_id, Int64, null: true
    column :bio, String, default: ""
  end
end
class Profile
  include CQL::ActiveRecord::Model(Int64)
  property user_id : Int64?
  property bio : String = ""
  def initialize(@bio : String = "")
  end
end
class User
  property name : String = ""
  def initialize(@name : String = "")
  end
end
-->

```crystal
class User
  include CQL::ActiveRecord::Model(Int64)
  has_one :profile, Profile, autosave: true
end

user = User.new("Ada")
user.build_profile(bio: "Hello")   # held, not saved; user may be new
user.save!                         # INSERT the user, then the profile with its user_id

user.profile.not_nil!.bio = "Edited"
user.save!                         # also saves the profile it holds
```

On a new user the writer (`user.profile = Profile.new("Hi")`) only holds the profile; on a saved user it saves it at
once, as without `autosave`, and not the user, even when `Profile` autosaves its `belongs_to :user`. The profile held is saved with `save` when it is new or has unsaved changes; without
`DirtyTracking` on `Profile` it is saved with every save of the user. A profile that is not saved rolls the user's
write back: `save` returns false with `user.errors[:profile]` (`profile is invalid: bio must be present`), and
`save!` raises `CQL::RecordNotSaved` (on a bare `DB::Connection` outside a transaction, where there is nothing to roll
back, `save` raises `DB::Rollback` and the user stays written). Only `save` and `save!` autosave. `build_profile` on
a saved user replaces the profile held, not the one in the
database: the old row keeps its `user_id` until you clear it.

## When the Parent Is Deleted

With `dependent:` declared, `user.delete!` reads the profile from the database (not the cache) and disposes of it first, also when `Profile`'s `default_scope` or soft-delete filter hides it:

| `dependent:` | Effect on the profile |
|---|---|
| `:destroy` | Calls its `delete!`, so its callbacks run. If one halts, `RelationError` is raised and nothing is deleted. |
| `:delete` | Deletes its row without callbacks |
| `:nullify` | Sets `user_id` to NULL and saves it |
| not declared | Nothing; the database's foreign key decides |

A `default_scope` that tells kinds of rows apart (`where(kind: "avatar")` on a table of attachments) does not limit this: the user's rows of every kind are disposed of. Leave `dependent:` out there, and delete the profile yourself, in one transaction with the user.

The strategy and the user's `DELETE` run in one transaction, soft deletes apply it too, and `User.where(...).delete_all` goes record by record, as for [has_many](has-many.md#when-the-parent-is-deleted).

## See Also

- [Set Up Belongs To](belongs-to.md)
- [Set Up Has Many](has-many.md)
- [Avoid N+1 Queries](../performance/n-plus-one.md)
- [Create Indexes](../migrations/indexes.md)
- [Define a Model](../models/define-model.md)
