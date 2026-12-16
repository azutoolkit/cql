---
description: "Rewrite an attribute's value with normalizes, so it is stored and searched in one spelling."
---

# Normalize Attributes

`normalizes` takes one or more properties and a function of the property's type. The function rewrites each value,
so `" Ada@Example.COM "` is stored and searched as `"ada@example.com"`.

## Declare a Normalizer

```crystal
require "cql"

AppDB = CQL::Schema.define(:app, adapter: CQL::Adapter::SQLite, uri: "sqlite3://./app.db") do
  table :users do
    primary :id, Int64, auto_increment: true
    text :email
    text :name, null: true
    text :nickname, null: true
  end
end

class User
  include CQL::ActiveRecord::Model(Int64)
  db_context AppDB, :users

  property email : String = ""
  property name : String?
  property nickname : String?

  normalizes :email, with: ->(value : String) { value.strip.downcase }
  normalizes :name, with: ->(value : String) { value.strip }
  normalizes :nickname, with: ->(value : String?) { value.presence || "anonymous" }, apply_to_nil: true

  def initialize(@email : String = "", @name : String? = nil)
  end
end
```

Declare `normalizes` after the properties it names, and once per property in a class, or compilation fails. nil is left alone unless you pass
`apply_to_nil: true`; the function then takes a nilable value. Give the function a result that does not change when
it is run again, because a value can pass through it more than once.

## Where Values Are Normalized

```crystal
user = User.new
user.email = " Ada@Example.COM "     # => "ada@example.com"

User.new(" LIN@EXAMPLE.COM ").save!  # stored as "lin@example.com"
User.create!(email: " A@X ")         # stored as "a@x"
User.find_by(email: "ADA@example.com ")
User.where(email: [" ADA@example.com", "LIN@EXAMPLE.COM"]).count # => 2
User.normalize_value_for(:email, " B@X ") # => "b@x"
```

A value is normalized:

- when it is assigned: the setter, `attributes(...)`, `update_column`, `update_columns`;
- before a new record is validated or inserted (`valid?`, `save`, `create!(record)`), so values its constructor set are normalized too;
- in keyword writes: `create!`, `update!(id, ...)`, `insert_all`, `upsert_all`, `update_all`;
- in keyword finders: `where`, `find_by`, `exists?`, `where.not`, `rewhere`, `delete_by!` and an association's `find` and `find_by`, each element of an array included.

Not normalized:

- rows read from the database: a row stored before the normalizer existed keeps its old spelling, even through
  `valid?`, `save`, `update!` and `reload!`, until that attribute is assigned. Read it, call `record.normalize_attribute(:email)` (the property's name, not its column key), then save it;
- `Hash` arguments, typed `where { }` blocks and qualified keys (`"users.email": ...`);
- keys a keyword write leaves out: `User.create!(email: "a@x")` stores `NULL` in `nickname` even with
  `apply_to_nil: true`, because it inserts only the keys it is given. Build the record with `new` and `save!` instead;
- a subclass's normalizer when you query through its parent (`User.where` uses `User`'s normalizers).

A subclass inherits its parent's normalizers and may replace one with its own `normalizes`.

## See Also

- [Define a Model](define-model.md)
- [Add Validations](add-validations.md)
- [Use Callbacks](use-callbacks.md)
