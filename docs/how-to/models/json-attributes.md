---
description: "Give a model a JSON::Any property for a json or jsonb column: written as JSON text, read back as a document."
---

# Store JSON Documents

A property typed `JSON::Any` (or `JSON::Any?`) maps a `json` column. It needs no converter annotation: CQL writes
the document as its JSON text and parses it when the row is read.

## Declare the Column and the Property

```crystal
require "cql"

AppDB = CQL::Schema.define(:app, adapter: CQL::Adapter::SQLite, uri: "sqlite3://./app.db") do
  table :profiles do
    primary :id, Int64, auto_increment: true
    text :name
    json :settings, null: true
    json :tags
  end
end

class Profile
  include CQL::ActiveRecord::Model(Int64)
  db_context AppDB, :profiles

  property name : String = ""
  property settings : JSON::Any?
  property tags : JSON::Any = JSON.parse("[]")

  def initialize(@name = "")
  end
end

profile = Profile.new("ada")
profile.settings = JSON.parse(%({"theme": "dark", "font_size": 12}))
profile.save!

Profile.find!(profile.id.not_nil!).settings.try(&.["theme"]) # => "dark"
Profile.update!(profile.id.not_nil!, tags: JSON.parse(%(["admin"])))
```

`json` is `JSONB` on PostgreSQL and CockroachDB, `JSON` on MySQL and `TEXT` on SQLite. The document is stored as its
compact JSON text everywhere; PostgreSQL keeps it as a document. It is tested on SQLite and on PostgreSQL with both
drivers (the pg shard and CQL's native engine); MySQL goes through the same text path but has no live test.

## What to Know

- The whole document is written when it changes. With dirty tracking, a document is compared by its JSON text, so an
  edit made in place (`settings.as_h["theme"] = JSON::Any.new("light")`) is a change too; `changes` and the saved
  values hold that text, not a `JSON::Any`.
- Text that is not valid JSON, given through `attributes(...)`, is not assigned; a row holding such text raises
  `JSON::ParseException` when it is read.
- `JSON.parse("null")` is a document and is stored as the JSON text `null`; assign `nil` to store SQL `NULL`.
- Querying inside a document (`->`, `@>`) is covered in [JSON and Geo Predicates](../advanced-sql/json-and-geo-predicates.md).
- `@[DB::Field(converter: CQL::JSONBConverter)]` is for a plain `DB::Serializable` struct; a model needs none.

## See Also

- [Define a Model](define-model.md)
- [Store Enums](enums.md)
- [Track Changes and Update Only Changed Columns](dirty-tracking.md)
- [JSON and Geo Predicates](../advanced-sql/json-and-geo-predicates.md)
