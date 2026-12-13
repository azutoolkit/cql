---
description: "Every predicate the validate macro accepts, the value it takes, when it passes and its default message."
---

# Validation Options Reference

The default message is what `errors.map(&.message)` returns.

`validate attribute, **options` (for example `validate :name, presence: true, size: 2..50, message: "Name is invalid"`) adds rules for the attribute; several calls on one attribute all apply. An unknown option or an attribute without a getter is a compile-time error (`CQL validation error in User: ...`).

## Predicates

| Option | Value | Passes when | Default message |
| :--- | :--- | :--- | :--- |
| **`presence`** | `true` | not `nil` and not `empty?` (value must respond to `empty?`, so not on numbers) | `name must be present` |
| **`required`** | `true` | not `nil`; `""` passes | `nick is required` |
| **`match`** | `Regex` | the `String` matches (the getter must be `String`, not `String?`) | `email must match the pattern /@/` |
| **`size`** | `Int32` or `Range` | `value.size` equals it, or is in the range (strings, arrays) | `code must have a size of 5`, `tags must have a size of 1..3` |
| **`gt`** | number or `Time` | `value > x` | `age must be greater than 0` |
| **`gte`** | number or `Time` | `value >= x` | `starts_at must be greater than or equal to Time.utc(2020, 1, 1)` |
| **`lt`** | number or `Time` | `value < x` | `age must be less than 150` |
| **`lte`** | number or `Time` | `value <= x` | `age must be less than or equal to 150` |
| **`eq`** | any | `value == x` | `priority must be equal to 1` |
| **`in`** | `Array` or `Range` | the value is included | `role must be included in ["admin", "user"]`, `rating must be included in 1..5` |
| **`exclude`** | `Array` or `Range` | the value is not included | `password must not be included in ["password", "123456"]` |
| **`confirmation`** | `Symbol` (another getter) | the two getters are equal | `password_confirmation confirmation doesn't match` |
| **`accept`** | `true`, a value, or an `Array` | `true`: one of `true "true" "1" "on" "yes"`; otherwise equal to the value or in the array | `terms must be accepted` |
| **`message`** | `String` | | Replaces the default message of every failing rule in that call |
| **`on`** | `:create`, `:update` or another `Symbol` | | Runs the call's rules only in that context: `on: :create` while the record is new, `on: :update` once it is saved |
| **`if`** | `Symbol` (a method) | | Runs the call's rules only when the method returns a truthy value |
| **`unless`** | `Symbol` (a method) | | Skips the call's rules when the method returns a truthy value |
| **`allow_nil`** | `true` | | Skips the call's rules when the value is `nil`; the predicates then see a non-nil value |
| **`allow_blank`** | `true` | | Skips the call's rules when the value is `nil`, a blank `String` or an empty collection |

`validate_with :method, on:, if:, unless:` registers a method that calls `errors.add`; it runs after the `validate`
rules, in declaration order. A condition or method name that the model does not define fails at compile time.

A `nil` value fails every predicate, so rules on a nilable getter also reject `nil` unless `allow_nil:` or
`allow_blank:` is set. `allow_blank:` does not count `false` as blank. Messages interpolate the option's source text, as in `Time.utc(2020, 1, 1)`.

<details>
<summary>A model that uses every predicate</summary>

```crystal
class User
  include CQL::ActiveRecord::Model(Int64)

  property name : String = ""
  property email : String = ""
  property age : Int32 = 0
  property role : String = "user"
  @[DB::Field(ignore: true)]
  property nick : String? = nil
  @[DB::Field(ignore: true)]
  property code : String = "12345"
  @[DB::Field(ignore: true)]
  property tags : Array(String) = [] of String
  @[DB::Field(ignore: true)]
  property priority : Int32 = 1
  @[DB::Field(ignore: true)]
  property starts_at : Time = Time.utc
  @[DB::Field(ignore: true)]
  property rating : Int32 = 3
  @[DB::Field(ignore: true)]
  property password : String? = nil
  @[DB::Field(ignore: true)]
  property password_confirmation : String? = nil
  @[DB::Field(ignore: true)]
  property terms : String? = nil

  validate :name, presence: true, size: 2..50
  validate :nick, required: true
  validate :email, match: /@/
  validate :code, size: 5
  validate :tags, size: 1..3
  validate :age, gt: 0, lte: 150
  validate :priority, eq: 1
  validate :starts_at, gte: Time.utc(2020, 1, 1)
  validate :role, in: ["admin", "user"]
  validate :rating, in: 1..5
  validate :password, exclude: ["password", "123456"]
  validate :password_confirmation, confirmation: :password
  validate :terms, accept: true

  def initialize
  end
end
```

</details>

## Methods

| Method | Returns | Behavior |
| :--- | :--- | :--- |
| **`record.errors`** | `CQL::Errors` | What the last `valid?`, `validate!` or `save` found, with errors added by `errors.add`; not recomputed when an attribute changes. A record never validated is validated when it is read; `errors(context)` runs that context's rules now. Each `Error` has `field : Symbol`, `message : String` and `type : Symbol?` (the predicate's name). |
| **`record.valid?`** | `Bool` | Runs every rule and custom validator into new errors; `true` when there are none. `invalid?` is its opposite. |
| **`record.validate!`** | `Bool` | `true`, or raises `CQL::ActiveRecord::Validations::ValidationError`, whose `message` joins the error messages with `,`. |
| `save` | | Returns `false` on an invalid record; `errors` lists what failed. |
| `save!`, instance `create!`, `collection.create(**attrs)` | | Call `validate!`, so an invalid record raises `ValidationError` (a `CQL::RecordInvalid`). |
| `Model.create!(**attrs)`, `update!`, `insert_all`, `upsert_all` | | Do not validate. |

### `CQL::Errors`

| Method | Returns | Behavior |
| :--- | :--- | :--- |
| `add(field, message, type = nil)` | `Error` | Adds an error; `type` is what `details` and `added?` report (`:invalid` when nil). |
| `[](field)`, `messages_for(field)` | `Array(String)` | The field's messages. `[](index)` still returns the `Error` at that position. |
| `include?(field)` | `Bool` | Whether the field has an error. |
| `added?(field, type)`, `added?(field, message)` | `Bool` | Whether the field has an error of that type, or with that message. |
| `delete(field)` | `Array(Error)` | Removes and returns the field's errors. |
| `merge!(other)` | `self` | Adds another `CQL::Errors`' errors. |
| `clear`, `size`, `empty?`, `each`, `map`, `first`, `to_a` | | As an `Array(Error)` would. |
| `messages`, `full_messages` | `Array(String)` | Every message; CQL's messages name their field, so the two are equal. |
| `attribute_names`, `group_by_attribute` | | The fields with errors; the errors by field. |
| `details` | `Hash(Symbol, Array({error: Symbol}))` | Each field's error types. |
| `to_h`, `to_json` | | Each field's messages: `{"email":["email must be present"]}`. |

`errors`, `valid?` and `validate!` take an optional context. Without one, a model uses `:create` for a new record and `:update` for a saved one, the contexts `save` uses; a class that includes only `Validations` then runs only the rules without `on:`.

```crystal
user = User.new
user.valid?                                  # => false
user.errors.map { |e| {e.field, e.message} } # => [{:name, "name must be present"}, ...]
user.validate!                               # raises ValidationError: "name must be present,name must have a size of 2..50,..."
```

## Custom validators

| API | Meaning |
| :--- | :--- |
| `class V < CQL::ActiveRecord::Validations::CustomValidator` | Subclass with `initialize(@record : Model)` and `valid? : Array(CQL::ActiveRecord::Validations::Error)`. Includes the predicate helpers (`gt?`, `presence?`, `match?`, ...). |
| `use V, ...` | Registers one or more validators on the model; their errors come before the `validate` rules' errors. |

```crystal
class DiscountValidator < CQL::ActiveRecord::Validations::CustomValidator
  def initialize(@record : Order)
  end

  def valid? : Array(CQL::ActiveRecord::Validations::Error)
    return [] of CQL::ActiveRecord::Validations::Error if @record.discount <= @record.total
    [CQL::ActiveRecord::Validations::Error.new(:discount, "cannot exceed total")]
  end
end

class Order
  include CQL::ActiveRecord::Model(Int64)

  property total : Float64 = 0.0
  property discount : Float64 = 0.0

  use DiscountValidator

  def initialize(@total : Float64 = 0.0, @discount : Float64 = 0.0)
  end
end

Order.new(10.0, 20.0).errors.map(&.message) # => ["cannot exceed total"]
```

There are no `format`, `uniqueness`, `length`, `numericality` or `inclusion` options. A `before_save` callback that returns `false` also stops a save, without adding errors.

## See Also

- [Add Validations](../../how-to/models/add-validations.md)
- [Fix Validation Errors](../../how-to/troubleshooting/validation-errors.md)
- [Callback Hooks Reference](callback-hooks.md)
- [Error Codes](../error-codes.md)
