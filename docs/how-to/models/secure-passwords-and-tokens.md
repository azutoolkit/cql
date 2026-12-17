---
description: "Store a password as a bcrypt digest and check it with authenticate, and give a model random tokens with has_secure_token."
---

# Store Passwords and Secure Tokens

`has_secure_password` keeps a password as a bcrypt digest, never as text. `has_secure_token` gives a column a random token when the record is inserted. Both use Crystal's standard library: no extra shard.

## Store a Password

The table needs a `password_digest` column. The macro declares the `password_digest` property, left out of JSON and YAML. A model that declares the property itself must do it before the macro, as `String?`.

```crystal
require "cql"

AppDB = CQL::Schema.define(:app, adapter: CQL::Adapter::SQLite, uri: "sqlite3://./app.db") do
  table :users do
    primary :id, Int64, auto_increment: true
    text :email
    text :password_digest
  end
end

class User
  include CQL::ActiveRecord::Model(Int64)
  db_context AppDB, :users

  property email : String = ""
  has_secure_password

  def initialize(@email = "")
  end
end

user = User.new("ada@example.com")
user.password = "correct horse"
user.password_confirmation = "correct horse" # optional
user.save!

found = User.find_by!(email: "ada@example.com")
found.authenticate("correct horse") # => found
found.authenticate("wrong")         # => nil
```

`password=` sets the digest at once. A nil password clears the password and the digest. An empty string changes nothing. The password stays in memory only. It is not written to the database, JSON or YAML, and it shows as `[FILTERED]` when the record is inspected. A record loaded from the database has no `password`, only the digest. `authenticate` returns nil for a nil, empty or malformed digest.

Three rules run with the model's validations:

- On create, and after the password was set to nil, a password is required (`password is required`).
- A password is at most 72 bytes, bcrypt's limit (`password is too long (maximum is 72 bytes)`); 71 (`maximum is 71 bytes`) when CQL is built with a Crystal older than 1.22.1, whose bcrypt counts the string's trailing NUL against the 72. A password that is too long never reaches the digest, so an update keeps the old one.
- When `password_confirmation` is given, it must equal the password (an error on `password_confirmation`).

Pass `validations: false` to skip them. Then a password over that limit raises `ArgumentError` when it is set.

`has_secure_password :recovery_password` adds a second password, stored in `recovery_password_digest` and checked with `authenticate_recovery_password`. Plain `authenticate` exists only for the default `password`.

{% hint style="warning" %}
The class `User.create!(email: ..., password: ...)` inserts columns directly, so it would lose the password. Naming the password there (or in `User.on(binding).create!`) fails to compile. Set the password on a record and `save!` it, as above.
{% endhint %}

Bcrypt is slow on purpose, and the default cost is `Crypto::Bcrypt::DEFAULT_COST` (11). The cost must be between 4 and 31. Lower it in the spec helper to keep specs fast:

```crystal
CQL::ActiveRecord::SecurePassword.cost = Crypto::Bcrypt::COST_RANGE.begin # 4, specs only
```

## Give a Record a Token

```crystal
AppDB.alter :users do
  add_column :api_token, String, null: true
  add_index :api_token, unique: true
end

class User
  has_secure_token :api_token
  has_secure_token :invite_code, length: 36
end

user = User.new("lin@example.com")
user.password = "correct horse"
user.save!
user.api_token            # => "pX27zsMN2ViQKta1bGfLmVJE"
user.regenerate_api_token # saves a new token and returns it
```

A token is set when the record is inserted, while it is nil or empty. That covers `save` (before its validations run), the instance and class `create!`, `find_or_create_by` and association `create`. Updates never change it, and neither do `insert_all` and `upsert_all`: give those rows their tokens with `CQL::ActiveRecord::SecureToken.generate`. A model that declares the property itself must do it before the macro, as `String?`. `regenerate_<name>` replaces it and saves the record with `save!`. Tokens are Base58 characters from `Random::Secure`, 24 by default, the minimum. `CQL::ActiveRecord::SecureToken.generate(length)` makes one without a model.

Give the column a unique index: a clash is very unlikely, but the index turns one into a `CQL::RecordNotUnique` instead of two records sharing a token. Rows that existed before the column keep NULL until something sets them, for example `User.all.each(&.regenerate_api_token)` in a data migration.

## See Also

- [Add Validations](add-validations.md)
- [Define a Model](define-model.md)
- [Use Callbacks](use-callbacks.md)
- [Store Enums](enums.md)
