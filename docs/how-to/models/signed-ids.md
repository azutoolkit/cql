---
description: "Put a tamper-proof token for a record in a link with signed_id, and turn it back into the record with find_signed."
---

# Sign Record Ids

`record.signed_id` returns a token that names the record; `Model.find_signed(token)` turns it back into the record.
A reader can see the id inside but cannot change it or make a token for another record, so it suits invitation,
password-reset and unsubscribe links.

## Configure the Secret

```crystal
require "cql"

CQL.config.signed_id_secret = ENV["CQL_SIGNED_ID_SECRET"] # raises when it is not set

AppDB = CQL::Schema.define(:app, adapter: CQL::Adapter::SQLite, uri: "sqlite3://./app.db") do
  table :users do
    primary :id, Int64, auto_increment: true
    text :email
  end
end

class User
  include CQL::ActiveRecord::Model(Int64)
  db_context AppDB, :users

  property email : String = ""

  def initialize(@email = "")
  end
end
```

The secret needs at least 32 random bytes (`openssl rand -hex 32`); without one, `signed_id` and `find_signed`
raise `CQL::Error`. Keep it out of the source: anyone who has it can sign a token for any record, and changing it
makes every token stop working. A model can use its own secret by defining `def self.signed_id_secret : String?`.

## Make and Read a Token

```crystal
user = User.new("ada@example.com").tap(&.save!)

token = user.signed_id(expires_in: 15.minutes, purpose: "password_reset")

User.find_signed(token, purpose: "password_reset")  # => the user
User.find_signed(token)                             # => nil: another purpose
User.find_signed!(token, purpose: "password_reset") # raises CQL::InvalidSignature when refused
```

`find_signed` returns nil, and `find_signed!` raises `CQL::InvalidSignature`, for a token that was changed, was
signed with another secret, was made for another table or purpose, or has expired (`expires_in:` or `expires_at:`).
When the token is valid but its record is gone, `find_signed` returns nil and `find_signed!` raises as `find!` does.

{% hint style="warning" %}
A signed id is signed, not encrypted: a reader can decode the id and purpose (not the table). It cannot be revoked
one by one before it expires, and two models on the same table and secret accept each other's tokens. Give tokens a
`purpose` and an expiry; for a token that must be cancelled, store it in a column (`has_secure_token`) instead.
{% endhint %}

## See Also

- [Store Passwords and Secure Tokens](secure-passwords-and-tokens.md)
- [Define a Model](define-model.md)
- [Configuration](../../reference/configuration.md)
