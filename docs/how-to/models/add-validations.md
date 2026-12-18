---
description: "Declare rules with validate so CQL checks a record before it saves it."
---

# Add Validations

## Declare Rules

```crystal
class User
  include CQL::ActiveRecord::Model(Int64)

  property name : String = ""
  property email : String = ""
  property age : Int32 = 30
  property password : String?

  validate :name, presence: true
  validate :email, required: true, match: /@/
  validate :age, gt: 0, lt: 120, message: "Age must be between 1 and 119"

  def initialize
  end

  def initialize(@name : String, @email : String, @age : Int32 = 30)
  end
end
```

Every option (`presence`, `required`, `match`, `size`, `gt`, `in`, `confirmation`, `accept` and the rest), the value it takes and the message it adds are listed in the [Validation Options Reference](../../reference/api/validation-options.md); `message:` replaces the message. Any other option, or a property the model does not define, fails at compile time.

Several `validate` calls on one property all apply. `on:` limits a call's rules to one kind of save:

<!-- docs-check: setup
class User
  property username : String = ""
  property slug : String = ""
  property account_id : Int64 = 0
end
-->

<!-- docs-check: in="class User" -->
```crystal
validate :password, presence: true, on: :create # only when save inserts the record
validate :name, size: 2..50, on: :update        # only when save updates it
```

`save`, `valid?` and `errors` check a new record as `:create` and a saved one as `:update`; pass a context to choose (`user.valid?(:update)`).

## Validate Only Sometimes

<!-- docs-check: setup
class Event
  include CQL::ActiveRecord::Model(Int64)
  db_context AppDB, :posts

  property summary : String?
  property seats : Int32 = 1
  property slug : String?
  property title : String?
  property starts_at : Time = Time.utc
  property ends_at : Time = Time.utc

  def published?; true; end
  def draft?; false; end
  def priced?; true; end
  private def within_budget; end
end
-->

<!-- docs-check: in="class Event" -->
```crystal
validate :summary, presence: true, if: :published?    # only while published? is true
validate :seats, gt: 0, unless: :draft?               # not while draft? is true
validate :slug, match: /\A[a-z-]+\z/, allow_nil: true  # nil passes; any other value is checked
validate :title, size: 3..40, allow_blank: true       # nil, "" and "  " pass
```

`if:` and `unless:` name a method of the model (private ones too) that is called each time the rules run. With
`allow_nil:` the predicates see a value that is not `nil`, so `match:` works on a `String?` property.

## Check With a Method

<!-- docs-check: in="class Event" -->
```crystal
validate_with :ends_after_start
validate_with :within_budget, on: :create, if: :priced?

private def ends_after_start
  errors.add(:ends_at, "ends_at must be after starts_at", :after_start) if ends_at <= starts_at
end
```

A `validate_with` method calls `errors.add` for what is wrong. It runs after the `validate` rules, in declaration
order, and takes `on:`, `if:` and `unless:`. A name that is not a method of the model fails at compile time.

## Check a Record

```crystal
user = User.new("", "invalid", -5)

user.valid?                   # => false
user.errors.map(&.message)    # => ["name must be present", "email must match the pattern /@/",
                              #     "Age must be between 1 and 119"]
user.errors.first.field       # => :name
user.errors[:name]            # => ["name must be present"]
user.errors.details[:name]    # => [{error: :presence}]

begin
  user.validate!
rescue ex : CQL::ActiveRecord::Validations::ValidationError
  ex.message                  # => "name must be present,email must match the pattern /@/,Age must be between 1 and 119"
end
```

`errors` returns a `CQL::Errors` holding what the last `valid?`, `validate!` or `save` found: each error has a
`field` (`Symbol`), a `message` and, for a built-in predicate, its `type` (`:presence`, `:match`, ...). It is not
recomputed when an attribute changes, so call `valid?` again after one; a record never validated is validated when
`errors` is first read. It reads like an array (`each`, `map`, `first`, `size`, `empty?`) and adds `errors[field]`,
`add`, `added?`, `delete`, `details`, `to_h` and `to_json`.

## Add an Error From a Callback

```crystal
class User
  before_validation :check_domain

  private def check_domain
    errors.add(:email, "email domain is not allowed", :domain) if email.ends_with?("@example.test")
  end
end

user = User.new("Ada", "ada@example.test")
user.save                     # => false
user.errors[:email]           # => ["email domain is not allowed"]
```

`save` starts with no errors before `before_validation`, so an error added there, in `after_validation` or by a
validator stops the save as a failed rule does (`save!` raises `ValidationError` with it). An error added in
`before_save` or later does not stop it: return `false` there instead. Do not call `valid?` from a validation callback:
it starts new errors and drops the ones added before it.

{% hint style="info" %}
A struct model's copy (from a getter, `try`, or assignment) shares its errors object until one of them is validated
again, and `==` between two struct records also compares their errors.
{% endhint %}

## Save With Validation

```crystal
user = User.new("", "invalid")

puts user.errors.map(&.message).join(", ") unless user.save # save is false: nothing is written
user.save!                    # raises CQL::RecordInvalid (a Validations::ValidationError)

User.new("Ada", "ada@example.com").create! # validates (raising like save!), then INSERT
User.create!(name: "", email: "x")         # no validation: INSERT as given
```

`save`, `save!` and the instance `create!` validate. The class method `User.create!(...)` and `update!` do not, so use `save` to update with validation. A `before_*` callback that returns `false` makes `save` return `false` too, and `save!` raise `CQL::RecordNotSaved` (see [Use Callbacks](use-callbacks.md)).

## Write a Custom Validator

Subclass `CustomValidator`, type the record in `initialize`, return errors from `valid?`, and register it with `use`:

```crystal
alias Error = CQL::ActiveRecord::Validations::Error

class PasswordValidator < CQL::ActiveRecord::Validations::CustomValidator
  def initialize(@record : User)
  end

  def valid? : Array(Error)
    password = @record.password || ""
    errors = [] of Error
    errors << Error.new(:password, "must be at least 8 characters") if password.size < 8
    # The built-in predicates (presence?, gt?, match? ...) are available here
    errors << Error.new(:password, "must contain a digit") unless match?(password, /\d/)
    errors
  end
end

class User
  use PasswordValidator
end
```

## Require a Unique Value

```crystal
class User
  validate :email, uniqueness: true
  validate :username, uniqueness: {case_sensitive: false}
  validate :slug, uniqueness: {scope: :account_id}   # unique per account
end

user.save          # => false when another row has the email
user.errors[:email] # => ["email has already been taken"]
```

Each rule runs one query for another row with the value. Two writers can both pass it, so back the rule with a
unique index (`index [:email], unique: true`): when the index refuses the second write, `save` reports the same
error instead of raising `CQL::RecordNotUnique`.

## Validate a Subclass

A subclass of a model checks the parent's rules and validators, then its own. The parent never checks a subclass's rules.

```crystal
class Admin < User
  validate :email, match: /@example\.com\z/, message: "admins use a company address"
end

Admin.new("Ada", "ada@gmail.com").valid?   # => false
User.new("Ada", "ada@gmail.com").valid?    # => true
```

## See Also

- [Validation Options Reference](../../reference/api/validation-options.md)
- [Use Callbacks](use-callbacks.md)
- [Define a Model](define-model.md)
- [Fix Validation Errors](../troubleshooting/validation-errors.md)
- [Create Indexes](../migrations/indexes.md)
