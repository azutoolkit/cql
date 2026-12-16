---
description: "Give a model a JSON::Any property for a json or jsonb column, and typed accessors for its keys with store_accessor."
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

## Read and Write Keys with `store_accessor`

`store_accessor` gives a document property typed accessors for some of its keys. Declare it after the property.

```crystal
class Preference
  include CQL::ActiveRecord::Model(Int64)
  db_context AppDB, :profiles

  property name : String = ""
  property settings : JSON::Any?
  property tags : JSON::Any = JSON.parse("[]")

  store_accessor :settings, theme : String = "light", font_size : Int32?, beta : Bool = false

  def initialize(@name = "")
  end
end

record = Preference.new("ada")
record.theme           # => "light" (no "theme" key yet)
record.font_size = 14  # settings is now {"font_size": 14}
record.font_size = nil # removes the key; a NULL document stays NULL
record.save!
```

- Types: `String`, `Int32`, `Int64`, `Float64`, `Bool` and `JSON::Any`, each optionally nilable. A non-nilable
  accessor needs a default. An accessor may not reuse the name of a method or of another accessor.
- A key that is missing, `null` or holds another type reads as the default, or nil without one. Other keys of the
  document are kept; a document that is not an object is read as empty and replaced by an object on the first write.
- A setter assigns a new document through the property's setter, so dirty tracking and `normalizes` see it.
- Accessors are not columns: set them on a record, not in keyword writes such as `create!(theme: ...)`, and query
  inside the document with [JSON predicates](../advanced-sql/json-and-geo-predicates.md).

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
